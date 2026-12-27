import XCTest
import Combine
import CoreGraphics
@testable import HikaTube

@MainActor
final class PlayerFullscreenStateTests: XCTestCase {
    func testRequestPublisherDeliversCommandsWithoutSwiftUIRendering() {
        let state = PlayerFullscreenState()
        var commands: [Bool] = []
        var storedValuesAtDelivery: [Bool] = []
        let subscription = state.$requested.sink { requested in
            commands.append(requested)
            storedValuesAtDelivery.append(state.requested)
        }
        defer { subscription.cancel() }

        // No mounted view, run-loop yield, or representable update is needed
        // for the native subscriber to receive either command.
        state.manualFullscreen = true
        XCTAssertEqual(commands, [false, true])
        XCTAssertTrue(state.requested)
        state.manualFullscreen = false
        XCTAssertEqual(commands, [false, true, false])
        XCTAssertFalse(state.requested)
        XCTAssertEqual(storedValuesAtDelivery, [false, false, true],
                       "The subscriber must consume the published payload; the backing property still holds the preceding command during delivery.")
    }

    func testManualPortraitExpansionSurvivesLayoutUntilLandscapeReturnsToPortrait() {
        let state = PlayerFullscreenState()
        var commands: [Bool] = []
        let subscription = state.$requested.sink { commands.append($0) }
        defer { subscription.cancel() }

        state.updateLayout(landscape: false, minimized: false)
        state.manualFullscreen = true
        state.updatePresentedSize(CGSize(width: 393, height: 852))
        state.updatePresentedSize(CGSize(width: 390, height: 844))
        XCTAssertTrue(state.manualFullscreen)
        XCTAssertTrue(state.requested, "A portrait presentation is valid when the user explicitly requested fullscreen.")

        state.updatePresentedSize(CGSize(width: 844, height: 390))
        XCTAssertTrue(state.requested)
        state.updatePresentedSize(CGSize(width: 390, height: 844))
        XCTAssertFalse(state.manualFullscreen)
        XCTAssertFalse(state.requested)
        XCTAssertEqual(commands, [false, true, false],
                       "Layout samples must not emit extra fullscreen cycles during the rotation round trip.")
    }

    func testNativeExitSuppressionBlocksRotationButAllowsExplicitExpansion() {
        let state = PlayerFullscreenState()
        var commands: [Bool] = []
        let subscription = state.$requested.sink { commands.append($0) }
        defer { subscription.cancel() }

        state.updatePresentedSize(CGSize(width: 852, height: 393))
        state.suppressLandscapeFullscreen = true
        state.updatePresentedSize(CGSize(width: 844, height: 390))
        XCTAssertFalse(state.requested, "Native Close must remain respected if the device stays in landscape.")

        state.manualFullscreen = true
        XCTAssertTrue(state.requested, "A new explicit request must work even while automatic expansion is suppressed.")
        state.updatePresentedSize(CGSize(width: 390, height: 844))
        XCTAssertFalse(state.manualFullscreen)
        XCTAssertFalse(state.suppressLandscapeFullscreen)
        XCTAssertFalse(state.requested)
        state.updatePresentedSize(CGSize(width: 844, height: 390))
        XCTAssertTrue(state.requested, "A new rotation after returning to portrait should expand normally.")
        XCTAssertEqual(commands, [false, true, false, true, false, true],
                       "Clearing manual intent and suppression together must produce one exit, without a transient reopen.")
    }

    func testMinimizeClearsManualIntentAndInvalidGeometryCannotChangeTheLayout() {
        let state = PlayerFullscreenState()
        state.manualFullscreen = true
        state.updateLayout(landscape: false, minimized: true)
        XCTAssertFalse(state.manualFullscreen)
        XCTAssertFalse(state.requested)

        // A final fullscreen layout callback can arrive after minimization.
        // It must not restore fullscreen or reinterpret invalid sizes as a
        // portrait transition that clears the user's suppression.
        state.updatePresentedSize(CGSize(width: 852, height: 393))
        state.suppressLandscapeFullscreen = true
        let invalidSizes = [
            CGSize.zero,
            CGSize(width: 0, height: 852),
            CGSize(width: 393, height: -1),
            CGSize(width: CGFloat.nan, height: 852),
            CGSize(width: 393, height: CGFloat.infinity)
        ]
        for size in invalidSizes {
            state.updatePresentedSize(size)
            XCTAssertTrue(state.landscape)
            XCTAssertTrue(state.minimized)
            XCTAssertTrue(state.suppressLandscapeFullscreen)
            XCTAssertFalse(state.manualFullscreen)
            XCTAssertFalse(state.requested)
        }

        state.updateLayout(landscape: false, minimized: false)
        XCTAssertFalse(state.requested, "Restoring the watch page in portrait must not replay the old manual fullscreen request.")
        XCTAssertFalse(state.suppressLandscapeFullscreen)
    }
}
