import XCTest
import AVKit
import SwiftUI
@testable import HikaTube

/// Real UIKit containment/presentation checks. The UI suite separately exercises
/// the native controls while a long generated video continues playing.
@MainActor
final class NativeFullscreenOwnershipTests: XCTestCase {
    func testNativeDismissalReattachesSameControllerAndDoesNotReopenForStaleRequest() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let session = PlayerSession(url: fixture.root.appendingPathComponent(fixture.entries[0].fileName)) { _ in }
        defer { session.stop() }
        let state = FullscreenProbeState()
        let host = UIHostingController(rootView: FullscreenProbeRoot(session: session, state: state))
        let window = try mount(host)
        defer { close(window) }
        try await waitUntil { self.playerController(in: host) != nil }
        let controller = try XCTUnwrap(playerController(in: host))
        let embeddedParent = try XCTUnwrap(controller.parent)
        let player = try XCTUnwrap(controller.player)
        let item = try XCTUnwrap(player.currentItem)
        XCTAssertTrue(controller.showsPlaybackControls)
        XCTAssertTrue(controller.allowsPictureInPicturePlayback)
        XCTAssertTrue(controller.canStartPictureInPictureAutomaticallyFromInline)
        XCTAssertFalse(controller.view.gestureRecognizers?.contains { $0.name == "HikaTubeRevealControls" } ?? false)

        state.requested = true
        try await waitUntil { controller.presentingViewController != nil && !controller.isBeingPresented }
        XCTAssertNil(controller.parent, "Native fullscreen must present the player directly, without a second app control layer.")
        XCTAssertTrue(controller.showsPlaybackControls)
        XCTAssertTrue(controller.player === player)
        XCTAssertTrue(player.currentItem === item)
        controller.dismiss(animated: false)
        try await waitUntil { controller.presentingViewController == nil && controller.parent === embeddedParent && state.exits == 1 }
        // The caller deliberately retains true for a short period. Dismissal
        // must not reopen before SwiftUI has propagated its new layout state.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(controller.presentingViewController)
        XCTAssertEqual(state.exits, 1)
        XCTAssertEqual(state.changes, [true, false])
        XCTAssertTrue(controller.player === player)
        XCTAssertTrue(player.currentItem === item)

        state.requested = false
        try await Task.sleep(for: .milliseconds(100))
        state.requested = true
        try await waitUntil { controller.presentingViewController != nil && !controller.isBeingPresented }
        XCTAssertTrue(self.playerController(in: host) === controller)
        state.requested = false
        try await waitUntil { controller.presentingViewController == nil && controller.parent === embeddedParent }
        XCTAssertTrue(controller.player === player)
        XCTAssertTrue(player.currentItem === item)
    }

    func testFullscreenWaitsForWindowAndCancelledRequestDoesNotPresentAfterAttachment() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let session = PlayerSession(url: fixture.root.appendingPathComponent(fixture.entries[0].fileName)) { _ in }
        defer { session.stop() }
        let state = FullscreenProbeState()
        state.requested = true
        let host = UIHostingController(rootView: FullscreenProbeRoot(session: session, state: state))
        host.loadViewIfNeeded()
        host.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(host.presentedViewController)
        state.requested = false
        try await Task.sleep(for: .milliseconds(100))
        let window = try mount(host)
        defer { close(window) }
        try await waitUntil { self.playerController(in: host)?.parent != nil }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(playerController(in: host)?.presentingViewController)
        XCTAssertTrue(state.changes.isEmpty)
        XCTAssertEqual(state.exits, 0)
        state.requested = true
        try await waitUntil { self.playerController(in: host)?.presentingViewController != nil }
        state.requested = false
        try await waitUntil { self.playerController(in: host)?.parent != nil && self.playerController(in: host)?.presentingViewController == nil }
    }

    func testExplicitFullscreenExitClearsExpandedLayoutWhilePictureInPictureIsActive() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let session = PlayerSession(url: fixture.root.appendingPathComponent(fixture.entries[0].fileName)) { _ in }
        defer { session.stop() }
        let state = FullscreenProbeState()
        let host = UIHostingController(rootView: FullscreenProbeRoot(session: session, state: state))
        let window = try mount(host)
        defer { close(window) }
        try await waitUntil { self.playerController(in: host)?.parent != nil }
        let controller = try XCTUnwrap(playerController(in: host))
        let retainedHost = try XCTUnwrap(controller.parent as? NativePlayerHostController)
        let item = session.player.currentItem
        state.requested = true
        try await waitUntil { controller.presentingViewController != nil && !controller.isBeingPresented }
        // Exercise the public delegate's active-PiP state without pretending
        // this fixture activates a system PiP window in the simulator.
        retainedHost.setPictureInPictureActive(true)
        controller.dismiss(animated: false)
        try await waitUntil { controller.parent === retainedHost && state.exits == 1 }
        XCTAssertTrue(session.player.currentItem === item)
        XCTAssertEqual(state.changes, [true, false])
        retainedHost.setPictureInPictureActive(false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(controller.presentingViewController, "Stopping PiP must not reopen a fullscreen request the user already dismissed.")
        XCTAssertEqual(state.exits, 1)
    }

    private func mount(_ host: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func close(_ window: UIWindow) {
        window.rootViewController?.dismiss(animated: false)
        let scene = window.windowScene
        window.isHidden = true
        window.rootViewController = nil
        window.windowScene = nil
        scene?.windows.first { !$0.isHidden && $0.windowLevel == .normal }?.makeKey()
    }

    private func playerController(in controller: UIViewController) -> AVPlayerViewController? {
        if let player = controller as? AVPlayerViewController { return player }
        if let presented = controller.presentedViewController, let player = playerController(in: presented) { return player }
        for child in controller.children {
            if let player = playerController(in: child) { return player }
        }
        return nil
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), file: file, line: line)
        if !condition() { throw NSError(domain: "NativeFullscreenOwnershipTests", code: 1) }
    }
}

@MainActor private final class FullscreenProbeState: ObservableObject {
    let fullscreen = PlayerFullscreenState()
    var requested: Bool {
        get { fullscreen.manualFullscreen }
        set { fullscreen.manualFullscreen = newValue }
    }
    @Published var exits = 0
    var changes: [Bool] = []
}

private struct FullscreenProbeRoot: View {
    @ObservedObject var session: PlayerSession
    @ObservedObject var state: FullscreenProbeState
    var body: some View {
        NativePlayer(session: session, onFullscreenChange: { state.changes.append($0) },
                     allowsPictureInPicture: true, fullscreenState: state.fullscreen,
                     onFullscreenExit: { state.exits += 1 })
            .frame(height: 220)
    }
}
