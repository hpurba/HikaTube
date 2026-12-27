import XCTest

final class FullscreenInteractionTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment["HIKATUBE_FULLSCREEN_UI_TEST"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        waitForState(["ready": "1", "playing": "1", "fullscreen": "0"], timeout: 15)
    }

    override func tearDownWithError() throws {
        if let app {
            attachLifecycleTrace()
            attachEvidence("Final fullscreen interaction state")
            app.terminate()
        }
        XCUIDevice.shared.orientation = .portrait
    }

    func testManualFullscreenHasOneNativeControlLayerThatHidesAndRevealsWhilePlaying() throws {
        let enter = app.buttons["watch-enter-fullscreen"]
        XCTAssertTrue(enter.waitForExistence(timeout: 5))
        XCTAssertTrue(enter.isHittable)
        enter.tap() // One real user touch; never invoke presentation methods.
        waitForState(["fullscreen": "1", "nativeControls": "1", "mini": "0"])
        assertContinuity()
        assertNoAppOverlay()

        let beforeIdle = try playhead()
        revealControlsIfNeeded()
        attachEvidence("Native fullscreen controls shown while playing")
        waitUntil("Every visible native control should hide after idle", timeout: 10) {
            !self.app.buttons.allElementsBoundByIndex.contains(where: \.isHittable)
                && !self.app.sliders.allElementsBoundByIndex.contains(where: \.isHittable)
        }
        assertNoAppOverlay()
        assertContinuity()
        XCTAssertGreaterThan(try playhead(), beforeIdle + 0.5, "Idle hiding must be observed during real playback, not on a paused screenshot.")
        attachEvidence("Native fullscreen controls hidden while playing")

        tapBareVideo()
        waitUntil("One tap reveals the native playback controls", timeout: 5) { self.playbackButton.isHittable }
        attachEvidence("Native fullscreen controls revealed by one tap")
        assertNoAppOverlay()
        try closeNativeFullscreenOnce()
        waitForState(["fullscreen": "0", "mini": "0", "playing": "1"])
        assertContinuity()
        XCTAssertTrue(app.buttons["watch-enter-fullscreen"].isHittable)
        attachEvidence("Manual fullscreen closed to the same inline player")
    }

    func testLandscapeExitDoesNotReenterAndInlineSwipeMinimizesAndRestoresSamePlayer() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForState(["fullscreen": "1", "nativeControls": "1", "playing": "1"])
        assertContinuity()
        assertNoAppOverlay()
        revealControlsIfNeeded()
        attachEvidence("Rotation enters native landscape fullscreen", includeDeviceScreen: true)
        try closeNativeFullscreenOnce()
        waitForState(["fullscreen": "0", "mini": "0", "playing": "1"])
        let exitedAt = try playhead()
        waitUntil("Playback continues after native exit without immediately reopening fullscreen", timeout: 5) {
            let state = self.diagnostics
            return state["fullscreen"] == "0" && (Double(state["time"] ?? "") ?? 0) > exitedAt + 1
        }
        assertContinuity()
        attachEvidence("Native landscape exit stays inline")

        XCUIDevice.shared.orientation = .portrait
        waitUntil("Portrait inline watch is reachable", timeout: 5) { self.app.buttons["watch-minimize"].isHittable }
        let surface = playerSurface
        XCTAssertTrue(surface.exists)
        // Stay away from AVKit's central transport and top-corner buttons.
        let start = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.26))
        let end = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.92))
        start.press(forDuration: 0.05, thenDragTo: end)
        waitForState(["mini": "1", "fullscreen": "0", "nativeControls": "0", "playing": "1"])
        assertContinuity()
        attachEvidence("One downward swipe minimizes the playing video")
        let restore = app.buttons["Expand player"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertTrue(restore.isHittable)
        let beforeRestore = diagnostics
        let presentationCount = try XCTUnwrap(Int(beforeRestore["fullscreenPresentations"] ?? ""))
        XCTAssertGreaterThan(presentationCount, 0, "The counter must include the earlier real landscape presentation.")
        let restoredFromTime = try XCTUnwrap(Double(beforeRestore["time"] ?? ""))
        restore.tap()
        let settledAfter = Date().addingTimeInterval(1.5)
        waitForState(["mini": "0", "fullscreen": "0", "nativeControls": "1", "playing": "1"])
        waitUntil("Inline restoration settles while playback advances", timeout: 5) {
            guard Date() >= settledAfter else { return false }
            let state = self.diagnostics
            return state["mini"] == "0" && state["fullscreen"] == "0" && state["playing"] == "1"
                && (Double(state["time"] ?? "") ?? 0) > restoredFromTime + 0.75
        }
        XCTAssertEqual(try XCTUnwrap(Int(diagnostics["fullscreenPresentations"] ?? "")), presentationCount,
                       "Restoring a portrait mini-player must not briefly present and dismiss fullscreen during its animation.")
        assertContinuity()
        XCTAssertTrue(app.buttons["watch-enter-fullscreen"].isHittable)
        attachEvidence("Mini-player restored without replacing its video")
    }

    func testDownwardSwipeFromFullscreenMinimizesAndRestoresSamePlayer() throws {
        app.buttons["watch-enter-fullscreen"].tap()
        waitForState(["fullscreen": "1", "mini": "0", "playing": "1"])
        let surface = playerSurface
        let start = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.3))
        let end = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.75))
        start.press(forDuration: 0.05, thenDragTo: end)
        waitForState(["mini": "1", "fullscreen": "0", "playing": "1"])
        assertContinuity()
        app.buttons["Expand player"].tap()
        waitForState(["mini": "0", "fullscreen": "0", "playing": "1"])
        assertContinuity()
    }

    func testUserPausedPlaybackStaysPausedAfterNativeClose() throws {
        let enter = app.buttons["watch-enter-fullscreen"]
        XCTAssertTrue(enter.waitForExistence(timeout: 5))
        XCTAssertTrue(enter.isHittable)
        enter.tap()
        waitForState(["fullscreen": "1", "mini": "0", "playing": "1"])
        try pauseNativePlaybackOnce()
        waitForState(["fullscreen": "1", "playing": "0"])
        let pausedAt = try playhead()
        attachEvidence("User paused the native fullscreen player")

        try closeNativeFullscreenOnce()
        waitForState(["fullscreen": "0", "mini": "0", "playing": "0"])
        let checkAfter = Date().addingTimeInterval(1.5)
        waitUntil("Native exit must preserve the user's paused playback", timeout: 4) {
            Date() >= checkAfter && self.diagnostics["playing"] == "0"
        }
        assertContinuity(playing: false)
        XCTAssertEqual(try playhead(), pausedAt, accuracy: 0.2, "Close must not restart a video the user paused.")
        XCTAssertTrue(app.buttons["watch-enter-fullscreen"].isHittable)
        attachEvidence("Native Close preserves the paused inline player")
    }

    func testRotationRoundTripReturnsInlineWithoutReplacingOrPausingPlayback() throws {
        let initialTime = try playhead()
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForState(["fullscreen": "1", "nativeControls": "1", "mini": "0", "playing": "1"])
        assertContinuity()
        assertNoAppOverlay()
        waitUntil("Playback advances after rotating into fullscreen", timeout: 5) {
            let state = self.diagnostics
            return state["fullscreen"] == "1" && state["playing"] == "1"
                && (Double(state["time"] ?? "") ?? 0) > initialTime + 0.5
        }
        attachEvidence("Rotation round trip landscape player", includeDeviceScreen: true)
        let landscapeTime = try playhead()

        // Rotation itself must exit; no Close tap or presentation test hook.
        XCUIDevice.shared.orientation = .portrait
        waitForState(["fullscreen": "0", "nativeControls": "1", "mini": "0", "playing": "1"])
        waitUntil("Playback advances after rotating back to inline", timeout: 5) {
            let state = self.diagnostics
            return state["fullscreen"] == "0" && state["playing"] == "1"
                && (Double(state["time"] ?? "") ?? 0) > landscapeTime + 0.5
        }
        assertContinuity()
        let minimize = app.buttons["watch-minimize"]
        XCTAssertTrue(minimize.isHittable)
        XCTAssertTrue(app.buttons["watch-enter-fullscreen"].isHittable)
        XCTAssertGreaterThanOrEqual(minimize.frame.minY, playerSurface.frame.maxY - 1,
                                    "Inline minimize belongs below the video, not over its native controls.")
        attachEvidence("Rotation round trip preserves the playing inline video", includeDeviceScreen: true)
    }

    private var playerSurface: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "native-player-surface").firstMatch
    }

    private var diagnostics: [String: String] {
        let surface = playerSurface
        let label = app.staticTexts["fullscreen-harness-state"]
        let text = (surface.exists ? surface.value as? String : nil) ?? (label.exists ? label.label : "")
        return Dictionary(text.split(separator: ";").compactMap { part -> (String, String)? in
            let pieces = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return pieces.count == 2 ? (pieces[0], pieces[1]) : nil
        }, uniquingKeysWith: { _, last in last })
    }

    private var playbackButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label IN %@", ["Pause", "Pause Playback", "Pause playback"])).firstMatch
    }

    private var transportButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label IN %@",
            ["Pause", "Pause Playback", "Pause playback", "Play", "Play Playback", "Play playback"])).firstMatch
    }

    private func revealControlsIfNeeded() {
        // Initial AVKit visibility can differ after a system transition. This
        // is one state-driven reveal, never a retry of an unsuccessful touch.
        if !playbackButton.isHittable { tapBareVideo() }
        waitUntil("Native Pause control is visible", timeout: 5) { self.playbackButton.isHittable }
    }

    private func pauseNativePlaybackOnce() throws {
        let pause = playbackButton
        var target: CGPoint?
        func captureVisibleTarget() -> Bool {
            guard pause.exists, pause.isHittable else { return false }
            let frame = pause.frame
            let bounds = app.frame
            guard frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
                  frame.width > 0, frame.height > 0, bounds.contains(frame) else { return false }
            target = CGPoint(x: frame.midX - bounds.minX, y: frame.midY - bounds.minY)
            return true
        }
        if !captureVisibleTarget() {
            tapBareVideo()
            waitUntil("The native Pause touch target is visible", timeout: 5) { captureVisibleTarget() }
        }
        let point = try XCTUnwrap(target)
        // A native element tap attempts an implicit scroll, during which AVKit
        // can hide its controls. Touch its observed center once immediately;
        // the following paused-state assertion verifies actual dispatch.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x, dy: point.y)).tap()
    }

    private func nativeCloseButton() throws -> XCUIElement {
        // AVKit owns the button and may call it Close or Done on different
        // supported SDKs. Discover its semantics and position, preserving the
        // actual tree/screenshot instead of silently tapping a guessed point.
        let bounds = app.frame
        let semanticMatches = app.buttons.matching(NSPredicate(format:
            "label IN[c] %@ OR identifier CONTAINS[c] 'close' OR identifier CONTAINS[c] 'done'",
            ["close", "done", "exit full screen", "exit fullscreen"]))
        let candidates = semanticMatches.allElementsBoundByIndex.filter { element in
            guard element.isHittable else { return false }
            let frame = element.frame
            return frame.width > 0 && frame.height > 0 && bounds.contains(frame)
                && frame.midX < bounds.minX + bounds.width * 0.4
                && frame.midY < bounds.minY + bounds.height * 0.35
        }
        XCTAssertEqual(candidates.count, 1, "Expected one visible native exit button. \(app.debugDescription)")
        return try XCTUnwrap(candidates.first)
    }

    private func closeNativeFullscreenOnce() throws {
        // Earlier evidence collection can outlast AVKit's idle timer. Reveal
        // only when needed, then resolve and touch Close without another
        // screenshot, hierarchy capture, or duplicate button lookup.
        if !transportButton.isHittable {
            tapBareVideo()
            waitUntil("Native controls are visible before Close", timeout: 5) { self.transportButton.isHittable }
        }
        let close = try nativeCloseButton()
        close.tap()
    }

    private func tapBareVideo() {
        let surface = playerSurface
        XCTAssertTrue(surface.exists)
        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.4)).tap()
    }

    private func assertNoAppOverlay(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(app.buttons["watch-minimize"].isHittable, "Inline minimize chrome must not overlay native fullscreen.", file: file, line: line)
        XCTAssertFalse(app.buttons["AirPlay devices"].isHittable, "A second app route picker must not overlay AVKit's controls.", file: file, line: line)
        XCTAssertFalse(app.staticTexts["Generated fullscreen fixture"].isHittable, "The app title header must not overlap AVKit's controls.", file: file, line: line)
    }

    private func assertContinuity(playing: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        let values = diagnostics
        for key in ["controllerSame", "playerSame", "itemSame", "controllers"] {
            XCTAssertEqual(values[key], "1", "\(key): \(values)", file: file, line: line)
        }
        XCTAssertEqual(values["playing"], playing ? "1" : "0", "\(values)", file: file, line: line)
        XCTAssertEqual(values["requests"], "0", "The fixture must stay offline.", file: file, line: line)
    }

    private func playhead() throws -> Double { try XCTUnwrap(Double(diagnostics["time"] ?? "")) }

    private func waitForState(_ values: [String: String], timeout: TimeInterval = 8,
                              file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("Expected \(values)", timeout: timeout, file: file, line: line) {
            let actual = self.diagnostics
            return values.allSatisfy { actual[$0.key] == $0.value }
        }
    }

    private func waitUntil(_ message: String, timeout: TimeInterval,
                           file: StaticString = #filePath, line: UInt = #line, condition: @escaping () -> Bool) {
        let predicate = NSPredicate { _, _ in condition() }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout)
        XCTAssertEqual(result, .completed, "\(message); diagnostics: \(diagnostics)", file: file, line: line)
    }

    private func attachEvidence(_ name: String, includeDeviceScreen: Bool = false) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        if includeDeviceScreen {
            let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screen.name = name + " device screen"
            screen.lifetime = .keepAlways
            add(screen)
        }
        attachHierarchy(name)
    }

    private func attachLifecycleTrace() {
        let surface = playerSurface
        let trace = XCTAttachment(string: surface.exists ? surface.label : "Native player surface is absent.")
        trace.name = "nativeLifecycleTrace"
        trace.lifetime = .keepAlways
        add(trace)
    }

    private func attachHierarchy(_ name: String) {
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + " accessibility"
        tree.lifetime = .keepAlways
        add(tree)
    }
}
