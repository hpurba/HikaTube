import XCTest
import AVFoundation
import AVKit
import Combine
import SwiftUI
import HikaTubeCore
@testable import HikaTube

/// Real generated local MP4s exercise watch-page continuity and revocation.
/// No backend, account, signed URL, or physical-device acceptance is involved.
final class WatchCoordinatorTests: XCTestCase {
    @MainActor
    func testNaturalCompletionAdvancesOnceUsingTheSamePlayer() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let watch = WatchCoordinator(offline: fixture.entries[0])
        let run = Task { await watch.run(model: model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let session = try XCTUnwrap(watch.session)
        let player = session.player
        let firstItem = try XCTUnwrap(player.currentItem)
        try await waitUntil { watch.item?.id == fixture.entries[1].queueID }
        XCTAssertTrue(watch.session === session)
        XCTAssertTrue(session.player === player)
        XCTAssertFalse(player.currentItem === firstItem)
        XCTAssertEqual(session.completedVideoCount, 1)
        XCTAssertNil(watch.playbackQueue?.nextID)
        XCTAssertNil(watch.nextError)
        run.cancel()
        await run.value
    }

    @MainActor
    func testOfflineNextAndFullscreenReentryPreserveTheCurrentPlayerItem() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let watch = WatchCoordinator(offline: fixture.entries[0])
        var run = Task { await watch.run(model: model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        let firstItem = try XCTUnwrap(player.currentItem)
        XCTAssertTrue(watch.isPlayingOffline)
        watch.playNext(model: model)
        try await waitUntil { watch.item?.id == fixture.entries[1].queueID && (player.currentTime().seconds > 0.2) }
        let nextItem = try XCTUnwrap(player.currentItem)
        XCTAssertFalse(firstItem === nextItem)
        XCTAssertTrue(watch.session?.player === player)
        // AVKit fullscreen can cancel and recreate the inline view's task.
        run.cancel()
        await run.value
        run = Task { await watch.run(model: model) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(watch.item?.id, fixture.entries[1].queueID)
        XCTAssertTrue(player.currentItem === nextItem, "Re-entry must not reset the initial video or reload a local file.")
        XCTAssertTrue(watch.session?.player === player)
        XCTAssertNil(watch.playbackError)
        XCTAssertTrue(model.playbackReports.pending.allSatisfy { $0.server == fixture.entries[0].origin })
        run.cancel()
        await run.value
    }

    @MainActor
    func testLocalAccessMonitorRevokesPlaybackWhileInlineTaskIsCancelled() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let watch = WatchCoordinator(offline: fixture.entries[0])
        let run = Task { await watch.run(model: model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        run.cancel()
        await run.value
        try fixture.library.remove(fixture.entries[0])
        try await waitUntil(timeout: 3) { player.currentItem == nil }
        XCTAssertNotNil(watch.playbackError)
        XCTAssertNotNil(watch.session?.error)
        XCTAssertFalse(watch.session?.isPlaying ?? true)
    }

    @MainActor
    func testMissingLocalEntryOnReentryImmediatelyReleasesTheOpenFile() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let watch = WatchCoordinator(offline: fixture.entries[0])
        let run = Task { await watch.run(model: model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        run.cancel()
        await run.value
        // No actor suspension between removal and re-entry: exercise the
        // missing-entry branch before the independent one-second monitor runs.
        try fixture.library.remove(fixture.entries[0])
        await watch.run(model: model)
        XCTAssertNil(player.currentItem)
        XCTAssertNotNil(watch.playbackError)
        XCTAssertNotNil(watch.session?.error)
    }

    @MainActor
    func testLandscapePlayerFillsWindowWithEitherNotchInset() async throws {
        for inset in [UIEdgeInsets(top: 0, left: 64, bottom: 21, right: 0),
                      UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 64)] {
            let state = WatchLayoutState()
            let probe = WatchLayoutProbe()
            let host = UIHostingController(rootView: WatchLayoutFixture(state: state, probe: probe))
            host.additionalSafeAreaInsets = inset
            let window = try foregroundWindow(host: host, size: CGSize(width: 852, height: 393))
            defer { close(window) }
            await layout(window: window, host: host, size: CGSize(width: 852, height: 393))
            let player = try XCTUnwrap(probe.player)
            let frame = player.convert(player.bounds, to: window)
            try attach(window, name: inset.left > 0 ? "Landscape notch left" : "Landscape notch right", expectsBluePlayer: true)
            XCTAssertEqual(frame.minX, window.bounds.minX, accuracy: 1, "A landscape notch must not shift the video.")
            XCTAssertEqual(frame.minY, window.bounds.minY, accuracy: 1)
            XCTAssertEqual(frame.width, window.bounds.width, accuracy: 1, "Safe-area width must not become right-side padding.")
            XCTAssertEqual(frame.height, window.bounds.height, accuracy: 1)
        }
    }

    @MainActor
    func testRotationRestoresInlinePlayerWithoutRecreatingIt() async throws {
        let state = WatchLayoutState()
        let probe = WatchLayoutProbe()
        let host = UIHostingController(rootView: WatchLayoutFixture(state: state, probe: probe))
        let window = try foregroundWindow(host: host, size: CGSize(width: 393, height: 852))
        defer { close(window) }
        await layout(window: window, host: host, size: CGSize(width: 393, height: 852))
        let original = try XCTUnwrap(probe.player)
        try attach(window, name: "Inline portrait before rotation", expectsBluePlayer: true)
        XCTAssertEqual(original.bounds.height, original.bounds.width * 9 / 16, accuracy: 1)
        state.manualFullscreen = true
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 64, bottom: 21, right: 0)
        await layout(window: window, host: host, size: CGSize(width: 852, height: 393))
        XCTAssertEqual(original.bounds.width, window.bounds.width, accuracy: 1)
        try attach(window, name: "Expanded landscape", expectsBluePlayer: true)
        host.additionalSafeAreaInsets = .zero
        await layout(window: window, host: host, size: CGSize(width: 393, height: 852))
        try attach(window, name: "Inline portrait restored", expectsBluePlayer: true)
        XCTAssertFalse(state.manualFullscreen, "Returning to portrait should restore the watch page.")
        XCTAssertEqual(original.bounds.height, original.bounds.width * 9 / 16, accuracy: 1)
        XCTAssertTrue(probe.player === original)
        XCTAssertEqual(probe.creationCount, 1, "Rotation must resize the existing player, not recreate it.")
    }

    @MainActor
    func testRestoringShortPlayerUsesOuterViewportOrientationWithoutTransientFullscreenRequests() async throws {
        let state = WatchLayoutState()
        let probe = WatchLayoutProbe()
        let fullscreen = PlayerFullscreenState()
        var requests: [Bool] = []
        let subscription = fullscreen.$requested.sink { requests.append($0) }
        defer { subscription.cancel() }
        let host = UIHostingController(rootView: RestoringWatchLayoutFixture(
            state: state, probe: probe, fullscreen: fullscreen, childHeight: 64))
        let portrait = CGSize(width: 393, height: 852)
        let window = try foregroundWindow(host: host, size: portrait)
        defer { close(window) }

        // These are successive bounds of an expanding child in the same
        // portrait viewport, not device rotations. The first three are wider
        // than tall even though their containing watch page is portrait.
        for height in [CGFloat(64), 180, 320, 700] {
            host.rootView = RestoringWatchLayoutFixture(
                state: state, probe: probe, fullscreen: fullscreen, childHeight: height)
            await layout(window: window, host: host, size: portrait)
            let player = try XCTUnwrap(probe.player)
            XCTAssertLessThanOrEqual(player.bounds.height, height * 0.6 + 1,
                                     "A short intermediate frame must retain inline space for the watch details.")
            XCTAssertFalse(fullscreen.requested)
        }
        XCTAssertEqual(requests, [false], "Even a brief true command would present another native fullscreen controller during restore.")
        let originalPlayer = try XCTUnwrap(probe.player)

        // The same child must still expand when the containing viewport
        // really is landscape; the override must not disable auto expansion.
        host.rootView = RestoringWatchLayoutFixture(
            state: state, probe: probe, fullscreen: fullscreen, childHeight: 180)
        await layout(window: window, host: host, size: CGSize(width: 852, height: 393))
        XCTAssertTrue(fullscreen.requested)
        XCTAssertFalse(state.manualFullscreen)
        XCTAssertEqual(requests, [false, true])
        XCTAssertTrue(probe.player === originalPlayer)
        XCTAssertEqual(probe.creationCount, 1)
    }

    @MainActor
    func testFullscreenExitInLandscapeKeepsDetailsReachableUntilPortraitOrExplicitExpansion() async throws {
        let state = WatchLayoutState()
        let probe = WatchLayoutProbe()
        let host = UIHostingController(rootView: WatchLayoutFixture(state: state, probe: probe))
        let window = try foregroundWindow(host: host, size: CGSize(width: 852, height: 393))
        defer { close(window) }
        await layout(window: window, host: host, size: CGSize(width: 852, height: 393))
        let player = try XCTUnwrap(probe.player)
        XCTAssertEqual(player.bounds.height, window.bounds.height, accuracy: 1)
        state.suppressLandscapeFullscreen = true
        await layout(window: window, host: host, size: CGSize(width: 852, height: 393))
        XCTAssertLessThanOrEqual(player.bounds.height, window.bounds.height * 0.6 + 1,
                                 "A denied portrait request must leave room for the watch details and minimize button.")
        XCTAssertTrue(probe.player === player)
        state.manualFullscreen = true
        await layout(window: window, host: host, size: CGSize(width: 852, height: 393))
        XCTAssertEqual(player.bounds.height, window.bounds.height, accuracy: 1)
        await layout(window: window, host: host, size: CGSize(width: 393, height: 852))
        XCTAssertFalse(state.manualFullscreen)
        XCTAssertFalse(state.suppressLandscapeFullscreen)
        XCTAssertEqual(probe.creationCount, 1)
    }

    @MainActor
    func testOfflineWatchViewRendersAndPreservesPlayerAcrossRotation() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let host = UIHostingController(rootView: WatchView(offline: fixture.entries[0])
            .environmentObject(model).environmentObject(model.settings).environmentObject(model.account)
            .preferredColorScheme(.dark).tint(.white))
        let window = try foregroundWindow(host: host, size: CGSize(width: 393, height: 852))
        defer { close(window) }
        await layout(window: window, host: host, size: CGSize(width: 393, height: 852))
        try await waitUntil { self.playerController(in: host)?.player?.currentTime().seconds ?? 0 > 0.2 }
        let controller = try XCTUnwrap(playerController(in: host))
        let player = try XCTUnwrap(controller.player)
        let currentItem = try XCTUnwrap(player.currentItem)
        // Playback has advanced. Freeze the generated fixture while capturing
        // snapshots so a slow CI renderer cannot trigger autoplay mid-test.
        player.pause()
        try attach(window, name: "Watch page portrait — generated local fixture")
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 64, bottom: 21, right: 0)
        await layout(window: window, host: host, size: CGSize(width: 852, height: 393))
        try await waitUntil { controller.presentingViewController != nil && !controller.isBeingPresented }
        let fullscreenWindow = try XCTUnwrap(controller.view.window)
        try attach(fullscreenWindow, name: "Native fullscreen — generated local fixture")
        let landscapeFrame = controller.view.convert(controller.view.bounds, to: fullscreenWindow)
        XCTAssertEqual(landscapeFrame.minX, 0, accuracy: 1)
        XCTAssertEqual(landscapeFrame.minY, 0, accuracy: 1)
        XCTAssertEqual(landscapeFrame.width, fullscreenWindow.bounds.width, accuracy: 1)
        XCTAssertEqual(landscapeFrame.height, fullscreenWindow.bounds.height, accuracy: 1)
        XCTAssertTrue(controller.showsPlaybackControls)
        XCTAssertTrue(playerController(in: host) === controller)
        XCTAssertTrue(player.currentItem === currentItem)
        host.additionalSafeAreaInsets = .zero
        await layout(window: window, host: host, size: CGSize(width: 393, height: 852))
        try await waitUntil { controller.presentingViewController == nil && controller.parent != nil }
        try await waitUntil { abs(controller.view.bounds.height - controller.view.bounds.width * 9 / 16) < 1 }
        try attach(window, name: "Watch page portrait restored — generated local fixture")
        XCTAssertTrue(player.currentItem === currentItem)
        XCTAssertEqual(controller.view.bounds.height, controller.view.bounds.width * 9 / 16, accuracy: 1)
        XCTAssertTrue((player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true)
    }

    @MainActor
    func testSuggestionsAreExplicitlyPagedAndFailureDoesNotInterruptPlayback() async throws {
        let fixture = try WatchBrowsingFixture()
        defer { fixture.remove() }
        await fixture.model.connect()
        XCTAssertTrue(fixture.model.isConnected)
        let watch = WatchCoordinator(offline: fixture.local.entries[0])
        let run = Task { await watch.run(model: fixture.model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        player.pause()
        let currentItem = try XCTUnwrap(player.currentItem)
        let initialRequests = await WatchBrowseProtocol.requests.count(suffix: "/suggestions", fixture: fixture.id)
        XCTAssertEqual(initialRequests, 0, "Opening playback must not eagerly request suggestions.")

        watch.loadSuggestions(model: fixture.model)
        try await fixture.nextRequest(suffix: "/suggestions").respond(["detail": "Suggestions unavailable"], status: 503)
        try await waitUntil { watch.suggestionsError != nil }
        XCTAssertTrue(player.currentItem === currentItem)
        XCTAssertNil(watch.playbackError)
        watch.loadSuggestions(model: fixture.model, force: true)
        try await fixture.nextRequest(suffix: "/suggestions").respond([
            "items": [WatchBrowseProtocol.video("abcdefghijk"), WatchBrowseProtocol.video("related-one"), WatchBrowseProtocol.video("related-one")],
            "next_page_token": "opaque+page=="
        ])
        try await waitUntil { watch.suggestionPages.items.count == 1 }
        XCTAssertEqual(watch.suggestionPages.items.map(\.id), ["related-one"])
        XCTAssertNil(watch.suggestionsError)
        let requestsBeforeMore = await WatchBrowseProtocol.requests.count(suffix: "/suggestions", fixture: fixture.id)
        XCTAssertEqual(requestsBeforeMore, 2)
        watch.loadMoreSuggestions(model: fixture.model)
        let more = try await fixture.nextRequest(suffix: "/suggestions")
        XCTAssertEqual(more.query("page_token"), "opaque+page==")
        try more.respond(["items": [WatchBrowseProtocol.video("related-one"), WatchBrowseProtocol.video("related-two")],
                          "next_page_token": "opaque+page=="])
        try await waitUntil { watch.suggestionPages.items.count == 2 }
        XCTAssertNil(watch.suggestionPages.nextPageToken, "A repeated token must stop pagination.")
        XCTAssertTrue(player.currentItem === currentItem)
        let queueWrites = await WatchBrowseProtocol.requests.count(suffix: "/queue", fixture: fixture.id, method: "POST")
        XCTAssertEqual(queueWrites, 0, "Browsing suggestions must not enqueue downloads.")
    }

    @MainActor
    func testChangingCommentOrderDiscardsThePreviousOrdersPendingPage() async throws {
        let fixture = try WatchBrowsingFixture()
        defer { fixture.remove() }
        await fixture.model.connect()
        let watch = WatchCoordinator(offline: fixture.local.entries[0])
        let run = Task { await watch.run(model: fixture.model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session != nil }
        watch.loadComments(model: fixture.model)
        let first = try await fixture.nextRequest(suffix: "/comments")
        XCTAssertEqual(first.query("order"), "relevance")
        try first.respond(["items": [WatchBrowseProtocol.comment("top")], "next_page_token": "top-more"])
        try await waitUntil { watch.commentPages.items.count == 1 }
        watch.session?.player.pause()
        watch.loadMoreComments(model: fixture.model)
        let stale = try await fixture.nextRequest(suffix: "/comments")
        watch.setCommentOrder(.newest, model: fixture.model)
        let newest = try await fixture.nextRequest(suffix: "/comments")
        XCTAssertEqual(newest.query("order"), "time")
        XCTAssertTrue(watch.commentPages.items.isEmpty)
        try newest.respond(["items": [WatchBrowseProtocol.comment("newest")]])
        try await waitUntil { watch.commentPages.items.map(\.id) == ["newest"] }
        try stale.respond(["items": [WatchBrowseProtocol.comment("stale-top")], "next_page_token": "stale-next"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(watch.commentPages.items.map(\.id), ["newest"])
        XCTAssertNil(watch.commentPages.nextPageToken)
        XCTAssertEqual(watch.commentOrder, .newest)
    }

    @MainActor
    func testCommentsOpenIndependentlyOfConnectionReadinessWithoutAffectingPlaybackOrAI() async throws {
        let fixture = try WatchBrowsingFixture()
        defer { fixture.remove() }
        XCTAssertFalse(fixture.model.isConnected)
        let watch = WatchCoordinator(offline: fixture.local.entries[0])
        let run = Task { await watch.run(model: fixture.model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        let item = try XCTUnwrap(player.currentItem)
        let time = player.currentTime().seconds
        let eagerRequests = await WatchBrowseProtocol.requests.count(suffix: "/comments", fixture: fixture.id)
        XCTAssertEqual(eagerRequests, 0, "Watching alone must not spend quota fetching comments.")
        XCTAssertFalse(watch.comments.hasLoaded)

        watch.loadComments(model: fixture.model)
        try await fixture.nextRequest(suffix: "/comments").respond(["items": [WatchBrowseProtocol.comment("shown")]])
        try await waitUntil { watch.commentPages.items.count == 1 }
        XCTAssertNil(watch.commentsError, "Comments do not require the unrelated queue connection check to succeed.")
        watch.setCommentOrder(.newest, model: fixture.model)
        try await fixture.nextRequest(suffix: "/comments").respond(["items": [WatchBrowseProtocol.comment("newest")]])
        try await waitUntil { watch.commentPages.items.map(\.id) == ["newest"] }
        try await waitUntil { player.currentTime().seconds > time + 0.1 }
        XCTAssertTrue(player.currentItem === item)
        XCTAssertNil(watch.playbackError)
        let overviewRequests = await WatchBrowseProtocol.requests.count(suffix: "/overview", fixture: fixture.id)
        let metadataRequests = await WatchBrowseProtocol.requests.count(suffix: "/videos/abcdefghijk", fixture: fixture.id)
        XCTAssertEqual(overviewRequests, 0, "Comment browsing cannot trigger AI work.")
        XCTAssertEqual(metadataRequests, 0, "Sorting comments does not refetch video metadata.")
    }

    @MainActor
    func testInterruptedSuggestionsCanLoadAgainWhenWatchPageReturns() async throws {
        let fixture = try WatchBrowsingFixture()
        defer { fixture.remove() }
        await fixture.model.connect()
        let watch = WatchCoordinator(offline: fixture.local.entries[0])
        var run = Task { await watch.run(model: fixture.model) }
        defer { run.cancel(); watch.stop() }
        try await waitUntil { watch.session != nil }
        watch.loadSuggestions(model: fixture.model)
        _ = try await fixture.nextRequest(suffix: "/suggestions")
        run.cancel()
        watch.stop()
        await run.value
        run = Task { await watch.run(model: fixture.model) }
        try await waitUntil { watch.session != nil }
        watch.loadSuggestions(model: fixture.model)
        try await fixture.nextRequest(suffix: "/suggestions").respond(["items": [WatchBrowseProtocol.video("after-return")]])
        try await waitUntil { watch.suggestionPages.items.map(\.id) == ["after-return"] }
        XCTAssertNil(watch.suggestionsError)
    }

    @MainActor
    private func playerController(in controller: UIViewController) -> AVPlayerViewController? {
        if let player = controller as? AVPlayerViewController { return player }
        if let presented = controller.presentedViewController, let player = playerController(in: presented) { return player }
        for child in controller.children {
            if let player = playerController(in: child) { return player }
        }
        return nil
    }

    @MainActor
    private func foregroundWindow(host: UIViewController, size: CGSize) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }, "Snapshot tests require the host app's foreground scene.")
        // An unassociated UIWindow can perform layout but cannot be snapshotted.
        // The original tests measured valid geometry yet retained black PNGs.
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        return window
    }

    @MainActor
    private func close(_ window: UIWindow) {
        let scene = window.windowScene
        window.isHidden = true
        window.rootViewController = nil
        window.windowScene = nil
        scene?.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })?.makeKey()
    }

    @MainActor
    private func attach(_ window: UIWindow, name: String, expectsBluePlayer: Bool = false) throws {
        XCTAssertEqual(window.windowScene?.activationState, .foregroundActive)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.preferredRange = .standard
        var completed = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            completed = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(completed, "UIKit must finish rendering every view before this image counts as visual evidence.")
        let pixels = try snapshotPixels(image)
        let samples = stride(from: 0, to: pixels.count, by: 4)
        let brightness = samples.map { max(pixels[$0], max(pixels[$0 + 1], pixels[$0 + 2])) }
        let brightCount = brightness.filter { $0 > 80 }.count
        XCTAssertGreaterThan(brightCount, 16, "Snapshot must contain rendered controls or media; black images are invalid evidence.")
        XCTAssertGreaterThan(Int(brightness.max() ?? 0) - Int(brightness.min() ?? 0), 32,
                             "Snapshot must contain visible detail, not a uniform blank fill.")
        if expectsBluePlayer {
            let blueCount = samples.filter {
                Int(pixels[$0 + 2]) > Int(pixels[$0]) + 40 && Int(pixels[$0 + 2]) > Int(pixels[$0 + 1]) + 30
            }.count
            XCTAssertGreaterThan(blueCount, brightness.count / 8,
                                 "The blue player probe must be visible, not just another app window or a blank background.")
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = completed && brightCount > 16 ? name : "INVALID CAPTURE — " + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func snapshotPixels(_ image: UIImage) throws -> [UInt8] {
        let cgImage = try XCTUnwrap(image.cgImage)
        let side = 128
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
        }
        return pixels
    }

    @MainActor
    private func layout<Content: View>(window: UIWindow, host: UIHostingController<Content>, size: CGSize) async {
        window.frame = CGRect(origin: .zero, size: size)
        host.view.frame = window.bounds
        window.setNeedsLayout()
        window.layoutIfNeeded()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        // SwiftUI publishes the new geometry and runs onChange on the next pass.
        try? await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 15, _ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for actual local playback or revocation.")
        if !predicate() { throw NSError(domain: "WatchCoordinatorTests", code: 1) }
    }
}

@MainActor struct WatchFixture {
    let root: URL
    let entries: [OfflineVideo]
    let library: OfflineLibrary
    let defaults: UserDefaults
    let defaultsSuite: String

    init(origin: String = "https://offline.example", videoID: String = "local_fixture") throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("HikaTube-watch-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = Bundle(for: WatchCoordinatorTests.self)
        let video = try XCTUnwrap(bundle.url(forResource: "generated-offline-video", withExtension: "mp4", subdirectory: "Fixtures")
                                 ?? bundle.url(forResource: "generated-offline-video", withExtension: "mp4"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var videos: [OfflineVideo] = []
        for id in ["first", "next"] {
            let item = try decoder.decode(QueueItem.self, from: JSONSerialization.data(withJSONObject: [
                "id": id, "video_id": videoID, "title": "Generated local video " + id,
                "status": "ready", "progress": 1,
                "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"
            ]))
            var entry = try OfflineVideo(origin: origin, item: item)
            try FileManager.default.copyItem(at: video, to: root.appendingPathComponent(entry.fileName))
            entry.byteCount = Int64(try Data(contentsOf: video).count)
            videos.append(entry)
        }
        entries = videos
        try JSONEncoder().encode(OfflineManifest(videos: videos)).write(to: root.appendingPathComponent("manifest.json"))
        library = OfflineLibrary(rootURL: root)
        defaultsSuite = "HikaTube-watch-tests-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
    }

    func remove() {
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor private final class WatchLayoutState: ObservableObject {
    @Published var manualFullscreen = false
    @Published var suppressLandscapeFullscreen = false
}

@MainActor private final class WatchLayoutProbe {
    var player: UIView?
    var creationCount = 0
}

private struct WatchLayoutFixture: View {
    @ObservedObject var state: WatchLayoutState
    let probe: WatchLayoutProbe
    var body: some View {
        WatchPlayerLayout(manualFullscreen: $state.manualFullscreen, suppressLandscapeFullscreen: $state.suppressLandscapeFullscreen) { _, _, _ in
            WatchLayoutPlayerProbe(probe: probe)
        } details: {
            Color.gray
        }
    }
}

private struct RestoringWatchLayoutFixture: View {
    @ObservedObject var state: WatchLayoutState
    let probe: WatchLayoutProbe
    let fullscreen: PlayerFullscreenState
    let childHeight: CGFloat

    var body: some View {
        GeometryReader { outer in
            VStack(spacing: 0) {
                WatchPlayerLayout(manualFullscreen: $state.manualFullscreen,
                                  suppressLandscapeFullscreen: $state.suppressLandscapeFullscreen,
                                  landscapeOverride: outer.size.width > outer.size.height,
                                  onLayoutChange: { fullscreen.updateLayout(landscape: $0, minimized: $1) }) { _, _, _ in
                    WatchLayoutPlayerProbe(probe: probe)
                } details: {
                    Color.gray
                }
                .frame(height: childHeight)
                Spacer(minLength: 0)
            }
        }
    }
}

private struct WatchLayoutPlayerProbe: UIViewRepresentable {
    let probe: WatchLayoutProbe
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .systemBlue
        view.layer.borderColor = UIColor.systemOrange.cgColor
        view.layer.borderWidth = 4
        let label = UILabel()
        label.text = "Player bounds"
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        probe.player = view
        probe.creationCount += 1
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { }
}

/// All requests are intercepted, including connect and retention reporting.
/// The synthetic bearer stays in this URLSession and never touches Keychain.
@MainActor private final class WatchBrowsingFixture {
    let id = UUID().uuidString
    let local: WatchFixture
    let model: AppModel
    let session: URLSession

    init() throws {
        let origin = try APIClient(settings: SettingsStore(), account: GoogleAccount()).backendOrigin
        local = try WatchFixture(origin: origin, videoID: "abcdefghijk")
        model = AppModel(offline: local.library, playbackDefaults: local.defaults)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WatchBrowseProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Watch-Fixture": id]
        session = URLSession(configuration: configuration)
        model.api = APIClient(settings: model.settings, account: model.account, session: session, credential: { "test-only" })
    }

    func nextRequest(suffix: String) async throws -> WatchBrowseProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let request = await WatchBrowseProtocol.requests.take(suffix: suffix, fixture: id) { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for mocked watch request: " + suffix)
        throw URLError(.timedOut)
    }

    func remove() {
        session.invalidateAndCancel()
        local.remove()
    }
}

private actor WatchBrowseRequests {
    private var pending: [WatchBrowseProtocol] = []
    private var all: [URLRequest] = []
    func append(_ request: WatchBrowseProtocol, held: Bool) {
        all.append(request.request)
        if held { pending.append(request) }
    }
    func take(suffix: String, fixture: String) -> WatchBrowseProtocol? {
        guard let index = pending.firstIndex(where: {
            $0.request.url?.path.hasSuffix(suffix) == true && $0.request.value(forHTTPHeaderField: "X-Watch-Fixture") == fixture
        }) else { return nil }
        return pending.remove(at: index)
    }
    func count(suffix: String, fixture: String, method: String? = nil) -> Int {
        all.filter { $0.url?.path.hasSuffix(suffix) == true && $0.value(forHTTPHeaderField: "X-Watch-Fixture") == fixture
            && (method == nil || $0.httpMethod == method) }.count
    }
}

private final class WatchBrowseProtocol: URLProtocol, @unchecked Sendable {
    static let requests = WatchBrowseRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let held = path.hasSuffix("/comments") || path.hasSuffix("/suggestions")
        Task {
            await Self.requests.append(self, held: held)
            guard !held else { return }
            do {
                if path == "/healthz" || path == "/readyz" { try respond([:]) }
                else if path == "/api/v1/config" {
                    let capabilities = ["youtube_browse", "youtube_account", "personalized_home_feed", "comments", "playlists",
                                        "downloads", "youtube_downloads", "overviews", "transcript_provider", "manual_transcripts", "airplay"]
                    try respond(["app_name": "Test backend", "version": "test", "capabilities": Dictionary(uniqueKeysWithValues: capabilities.map { ($0, false) })])
                } else if path == "/api/v1/queue" { try respond(["items": []]) }
                else if path.hasSuffix("/overview") { try respond(["status": "unavailable"]) }
                else if path.hasPrefix("/api/v1/queue/") {
                    try respond(["id": "first", "video_id": "abcdefghijk", "title": "Generated local video first",
                                 "status": "ready", "progress": 1, "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"])
                } else if path.hasPrefix("/api/v1/videos/") { try respond(Self.video("abcdefghijk")) }
                else { try respond(["detail": "Unexpected test endpoint"], status: 404) }
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    static func video(_ id: String) -> [String: Any] { ["id": id, "title": "Fixture video " + id, "channel": "Test channel"] }
    static func comment(_ id: String) -> [String: Any] { ["id": id, "author": "Test viewer", "text": "Comment " + id] }
    func query(_ name: String) -> String? {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == name })?.value }
    }
    func respond(_ object: [String: Any], status: Int = 200) throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                                   httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: object))
        client?.urlProtocolDidFinishLoading(self)
    }
}
