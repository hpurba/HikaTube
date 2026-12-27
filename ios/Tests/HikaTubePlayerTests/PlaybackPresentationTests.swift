import XCTest
import AVFoundation
import AVKit
import Combine
import SwiftUI
import HikaTubeCore
@testable import HikaTube

final class PlaybackPresentationTests: XCTestCase {
    @MainActor
    func testSuccessfulQueueDeletionClosesCurrentMiniPlayerButFailedDeletePreservesIt() async throws {
        let origin = try APIClient(settings: SettingsStore(), account: GoogleAccount(), credential: { "unused-test-token" }).backendOrigin
        let fixture = try WatchFixture(origin: origin)
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let requestID = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackDeleteProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        model.api = APIClient(settings: model.settings, account: model.account, session: session, credential: { requestID })
        let presentation = model.playbackPresentation
        presentation.open(offline: fixture.entries[0], model: model)
        defer { presentation.close() }
        let watch = try XCTUnwrap(presentation.watch)
        watch.autoplayNext = false
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        let item = try XCTUnwrap(player.currentItem)
        presentation.minimize()
        let failedDelete = Task { try await model.removeQueueItem(fixture.entries[0].queueID, expectedOrigin: origin) }
        let failedRequest = try await deleteRequest(id: requestID)
        XCTAssertEqual(failedRequest.request.url?.path, "/api/v1/queue/first")
        try failedRequest.respond(status: 503)
        do { try await failedDelete.value; XCTFail("A failed server delete must surface its error.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 503) }
        XCTAssertTrue(presentation.watch === watch)
        XCTAssertTrue(presentation.isMinimized)
        XCTAssertTrue(player.currentItem === item)

        let deletion = Task { try await model.removeQueueItem(fixture.entries[0].queueID, expectedOrigin: origin) }
        try await deleteRequest(id: requestID).respond(status: 200)
        try await deletion.value
        XCTAssertFalse(presentation.hasActivePlayback)
        XCTAssertNil(presentation.watch)
        XCTAssertNil(player.currentItem, "A successful delete must release buffered playback even while minimized.")
        XCTAssertEqual(player.rate, 0)
    }

    @MainActor
    func testMountedOverlayResizesBetweenWatchAndMiniPlayerWithoutRecreatingNativePlayer() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let presentation = model.playbackPresentation
        presentation.open(offline: fixture.entries[0], model: model)
        defer { presentation.close() }
        let watch = try XCTUnwrap(presentation.watch)
        watch.autoplayNext = false
        let layout = PlaybackOverlayTestLayout()
        let host = UIHostingController(rootView:
            PlaybackOverlayTestRoot(presentation: presentation, layout: layout)
                .environmentObject(model).environmentObject(model.settings).environmentObject(model.account)
                .preferredColorScheme(.dark).tint(.white))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
            scene.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })?.makeKey()
        }
        window.layoutIfNeeded()
        try await waitUntil { self.playerController(in: host)?.player?.currentTime().seconds ?? 0 > 0.2 }
        let controller = try XCTUnwrap(playerController(in: host))
        XCTAssertTrue(controller.allowsPictureInPicturePlayback)
        XCTAssertTrue(controller.canStartPictureInPictureAutomaticallyFromInline)
        let player = try XCTUnwrap(controller.player)
        let item = try XCTUnwrap(player.currentItem)
        player.pause() // Freeze fixture while slower CI renderers capture layouts.
        XCTAssertEqual(controller.view.bounds.height, controller.view.bounds.width * 9 / 16, accuracy: 1)
        try attach(window, name: "Shared watch — generated local fixture")

        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 64, bottom: 21, right: 0)
        window.frame = CGRect(x: 0, y: 0, width: 852, height: 393)
        host.view.frame = window.bounds
        window.setNeedsLayout()
        window.layoutIfNeeded()
        try await waitUntil { controller.presentingViewController != nil && !controller.isBeingPresented }
        let fullscreenWindow = try XCTUnwrap(controller.view.window)
        let landscapeFrame = controller.view.convert(controller.view.bounds, to: fullscreenWindow)
        XCTAssertEqual(landscapeFrame.minX, 0, accuracy: 1)
        XCTAssertEqual(landscapeFrame.minY, 0, accuracy: 1)
        XCTAssertEqual(landscapeFrame.width, fullscreenWindow.bounds.width, accuracy: 1)
        XCTAssertEqual(landscapeFrame.height, fullscreenWindow.bounds.height, accuracy: 1)
        XCTAssertTrue(controller.showsPlaybackControls)
        XCTAssertTrue(playerController(in: host) === controller)
        XCTAssertTrue(player.currentItem === item)
        try attach(fullscreenWindow, name: "Shared native fullscreen — generated local fixture")

        host.additionalSafeAreaInsets = .zero
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        host.view.frame = window.bounds
        window.setNeedsLayout()
        window.layoutIfNeeded()
        try await waitUntil { controller.presentingViewController == nil && controller.parent != nil }
        try await waitUntil { abs(controller.view.bounds.width - 393) < 1 && abs(controller.view.bounds.height - controller.view.bounds.width * 9 / 16) < 1 }

        presentation.minimize()
        try await waitUntil { abs(controller.view.bounds.width - 112) < 1 && abs(controller.view.bounds.height - 64) < 1 }
        try await waitUntil { !layout.tabBarFrame.isEmpty && layout.tabBarFrame.width < 500 }
        let miniFrame = controller.view.convert(controller.view.bounds, to: window)
        XCTAssertLessThanOrEqual(miniFrame.maxY, layout.tabBarFrame.minY - 5, "The mini-player must clear the actual native tab bar.")
        XCTAssertTrue(playerController(in: host) === controller)
        XCTAssertTrue(controller.player === player)
        XCTAssertTrue(player.currentItem === item)
        try attach(window, name: "Mini-player above tabs — generated local fixture")

        presentation.setPictureInPictureActive(true, for: watch)
        presentation.restore()
        presentation.setPictureInPictureActive(false, for: watch)
        try await waitUntil { controller.view.bounds.width > 300 && abs(controller.view.bounds.height - controller.view.bounds.width * 9 / 16) < 1 }
        XCTAssertTrue(playerController(in: host) === controller)
        XCTAssertTrue(controller.player === player)
        XCTAssertTrue(player.currentItem === item)
        try attach(window, name: "Shared watch restored — generated local fixture")
        presentation.close()
        XCTAssertNil(player.currentItem)
    }

    @MainActor
    func testMiniPlayerPictureInPictureAndRestoreKeepOnePlayingItemUntilClose() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let presentation = model.playbackPresentation
        presentation.open(offline: fixture.entries[0], model: model)
        defer { presentation.close() }
        let watch = try XCTUnwrap(presentation.watch)
        watch.autoplayNext = false
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        let currentItem = try XCTUnwrap(player.currentItem)
        let initialTime = player.currentTime().seconds

        presentation.minimize()
        XCTAssertTrue(presentation.isMinimized)
        XCTAssertTrue(presentation.hasActivePlayback)
        presentation.setPictureInPictureActive(true, for: watch)
        XCTAssertTrue(presentation.isPictureInPictureActive)
        // No view task exists in this test: the app-owned run remains active.
        try await waitUntil { player.currentTime().seconds > initialTime + 0.1 }
        presentation.restore()
        presentation.setPictureInPictureActive(false, for: watch)
        XCTAssertFalse(presentation.isMinimized)
        XCTAssertFalse(presentation.isPictureInPictureActive)
        XCTAssertTrue(presentation.watch === watch)
        XCTAssertTrue(watch.session?.player === player)
        XCTAssertTrue(player.currentItem === currentItem)
        XCTAssertNil(watch.playbackError)

        presentation.close()
        XCTAssertFalse(presentation.hasActivePlayback)
        XCTAssertNil(presentation.watch)
        XCTAssertNil(player.currentItem, "Closing the watch must release the playing file.")
        XCTAssertEqual(player.rate, 0)
    }

    @MainActor
    func testOpeningAnotherVideoStopsOldPlaybackAndIgnoresItsLatePiPCallbacks() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let presentation = model.playbackPresentation
        presentation.open(offline: fixture.entries[0], model: model)
        defer { presentation.close() }
        let old = try XCTUnwrap(presentation.watch)
        old.autoplayNext = false
        try await waitUntil { old.session?.player.currentItem != nil }
        let oldPlayer = try XCTUnwrap(old.session?.player)
        presentation.setPictureInPictureActive(true, for: old)
        presentation.minimize()

        presentation.open(offline: fixture.entries[1], model: model)
        let current = try XCTUnwrap(presentation.watch)
        current.autoplayNext = false
        XCTAssertFalse(current === old)
        XCTAssertNil(oldPlayer.currentItem)
        XCTAssertNil(old.session)
        XCTAssertFalse(presentation.isMinimized)
        XCTAssertFalse(presentation.isPictureInPictureActive)
        presentation.setPictureInPictureActive(true, for: old)
        XCTAssertFalse(presentation.isPictureInPictureActive)
        presentation.setPictureInPictureActive(true, for: current)
        presentation.setPictureInPictureActive(false, for: old)
        XCTAssertTrue(presentation.isPictureInPictureActive)
        try await waitUntil { current.session?.player.currentItem != nil }
        presentation.close()
        presentation.setPictureInPictureActive(true, for: current)
        XCTAssertFalse(presentation.isPictureInPictureActive)
    }

    @MainActor
    func testOpeningCurrentOfflineVideoAfterAutoplayRestoresWithoutReloading() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let presentation = model.playbackPresentation
        presentation.open(offline: fixture.entries[0], model: model)
        defer { presentation.close() }
        let watch = try XCTUnwrap(presentation.watch)
        try await waitUntil { watch.session?.player.currentTime().seconds ?? 0 > 0.2 }
        let player = try XCTUnwrap(watch.session?.player)
        watch.playNext(model: model)
        try await waitUntil { watch.item?.id == fixture.entries[1].queueID && !watch.isAdvancing }
        let currentItem = try XCTUnwrap(player.currentItem)
        presentation.minimize()
        presentation.open(offline: fixture.entries[1], model: model)
        XCTAssertFalse(presentation.isMinimized)
        XCTAssertTrue(presentation.watch === watch, "Compare the current video, not the initially opened video.")
        XCTAssertTrue(watch.session?.player === player)
        XCTAssertTrue(player.currentItem === currentItem)
    }

    @MainActor
    func testSameVideoReopenRestoresButDifferentAccountScopeCreatesFreshWatch() async throws {
        let fixture = try WatchFixture(videoID: "abcdefghijk")
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let presentation = model.playbackPresentation
        presentation.open(offline: fixture.entries[0], model: model)
        defer { presentation.close() }
        let initial = try XCTUnwrap(presentation.watch)
        presentation.minimize()
        presentation.open(video: try XCTUnwrap(fixture.entries[0].video), model: model)
        XCTAssertTrue(presentation.watch === initial)
        XCTAssertFalse(presentation.isMinimized)

        // A second app model supplies a different account/backend revision
        // without writing settings, signing out, or touching test credentials.
        let otherScope = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        presentation.open(offline: fixture.entries[0], model: otherScope)
        XCTAssertFalse(presentation.watch === initial)
        XCTAssertNil(initial.session)
        XCTAssertTrue(presentation.hasActivePlayback)
    }

    @MainActor
    func testPlayingClockStaysLocalWhileControlsAndPresentationRemainObservable() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = AppModel(offline: fixture.library, playbackDefaults: fixture.defaults)
        let presentation = model.playbackPresentation
        presentation.minimize()
        presentation.restore()
        XCTAssertFalse(presentation.hasActivePlayback)
        XCTAssertFalse(presentation.isMinimized)
        presentation.open(offline: fixture.entries[0], model: model)
        defer { presentation.close() }
        let watch = try XCTUnwrap(presentation.watch)
        watch.autoplayNext = false
        try await waitUntil { watch.session?.currentTime ?? 0 > 0.3 }
        let session = try XCTUnwrap(watch.session)
        let initialTime = session.currentTime
        var presentationChanges = 0
        var watchChanges = 0
        var clockChanges = 0
        let presentationObservation = presentation.objectWillChange.sink { presentationChanges += 1 }
        let watchObservation = watch.objectWillChange.sink { watchChanges += 1 }
        let clockObservation = session.$currentTime.dropFirst().sink { _ in clockChanges += 1 }
        defer { presentationObservation.cancel(); watchObservation.cancel(); clockObservation.cancel() }
        try await waitUntil { session.currentTime > initialTime + 0.6 }
        XCTAssertGreaterThan(clockChanges, 1, "The native player and open diagnostics must still receive real progress.")
        XCTAssertEqual(watchChanges, 0, "Playback timing must not redraw open menus/comments on the watch page.")
        XCTAssertEqual(presentationChanges, 0, "Playback timing must not invalidate AppModel and unrelated tabs.")

        session.togglePlayback()
        XCTAssertFalse(session.isPlaying)
        XCTAssertGreaterThan(watchChanges, 0, "Mini-player controls must still update when playback pauses.")
        XCTAssertEqual(presentationChanges, 0)
        presentation.minimize()
        XCTAssertGreaterThan(presentationChanges, 0)
        let minimizedChanges = presentationChanges
        presentation.restore()
        XCTAssertGreaterThan(presentationChanges, minimizedChanges)
        presentation.close()
        XCTAssertFalse(presentation.hasActivePlayback)
        XCTAssertNil(session.player.currentItem)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 15, _ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for actual local playback.")
        if !predicate() { throw NSError(domain: "PlaybackPresentationTests", code: 1) }
    }

    private func deleteRequest(id: String) async throws -> PlaybackDeleteProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let request = await PlaybackDeleteProtocol.requests.take(id: id) { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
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
    private func attach(_ window: UIWindow, name: String) throws {
        XCTAssertEqual(window.windowScene?.activationState, .foregroundActive)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.preferredRange = .standard
        var rendered = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            rendered = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(rendered)
        let cgImage = try XCTUnwrap(image.cgImage)
        let side = 128
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        let brightness = stride(from: 0, to: pixels.count, by: 4)
            .map { max(pixels[$0], max(pixels[$0 + 1], pixels[$0 + 2])) }
        XCTAssertGreaterThan(brightness.filter { $0 > 80 }.count, 16, "A blank snapshot is not valid visual evidence.")
        XCTAssertGreaterThan(Int(brightness.max() ?? 0) - Int(brightness.min() ?? 0), 32)
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private actor PlaybackDeleteRequests {
    private var pending: [PlaybackDeleteProtocol] = []
    func append(_ request: PlaybackDeleteProtocol) { pending.append(request) }
    func take(id: String) -> PlaybackDeleteProtocol? {
        guard let index = pending.firstIndex(where: {
            $0.request.httpMethod == "DELETE" && $0.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(id)"
        }) else { return nil }
        return pending.remove(at: index)
    }
}

private final class PlaybackDeleteProtocol: URLProtocol, @unchecked Sendable {
    static let requests = PlaybackDeleteRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.httpMethod == "DELETE" else {
            // Local playback reporting remains offline in this fixture.
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        Task { await Self.requests.append(self) }
    }
    override func stopLoading() { }
    func respond(status: Int) throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor private final class PlaybackOverlayTestLayout: ObservableObject {
    @Published var tabBarFrame = CGRect.zero
}

/// Match RootView's real TabView with per-tab navigation and overlay so
/// safe-area regressions from a parent tab bar cannot pass a standalone test.
private struct PlaybackOverlayTestRoot: View {
    @ObservedObject var presentation: PlaybackPresentation
    @ObservedObject var layout: PlaybackOverlayTestLayout
    var body: some View {
        TabView {
            NavigationStack {
                Text("Home").frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.background)
            }.tabItem { Label("Home", systemImage: "house.fill") }
            NavigationStack {
                Text("You").frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.background)
            }.tabItem { Label("You", systemImage: "person.crop.circle") }
        }
        .background(TabBarFrameReader { layout.tabBarFrame = $0 })
        .overlay { PlaybackOverlay(presentation: presentation, tabBarFrame: layout.tabBarFrame) }
    }
}
