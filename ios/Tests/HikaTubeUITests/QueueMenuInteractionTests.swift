import XCTest

final class QueueMenuInteractionTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["HIKATUBE_QUEUE_MENU_UI_TEST"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["queue-actions-menu-first"].waitForExistence(timeout: 10))
    }

    override func tearDownWithError() throws {
        if let app {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Queue menu interaction"
            attachment.lifetime = .keepAlways
            add(attachment)
            app.terminate()
        }
    }

    func testSingleMenuTapsSaveQueueCancelAndRetryWithoutStartingPlayback() {
        choose(.save, from: "menu-first")
        waitForState("first=preparing", "metadata=1", "playback=0", "unexpected=0")
        XCTAssertTrue(app.buttons["queue-play-menu-first"].label.contains("Preparing iPhone download"))

        choose(.save, from: "menu-second")
        waitForState("first=preparing", "second=queued", "metadata=1", "playback=0")
        XCTAssertTrue(app.buttons["queue-play-menu-second"].label.contains("Queued for iPhone"))

        choose(.cancel, from: "menu-first")
        waitForState("first=cancelled", "second=preparing", "metadata=2", "playback=0")
        choose(.retry, from: "menu-first")
        waitForState("first=queued", "second=preparing", "metadata=2", "unexpected=0")
        choose(.cancel, from: "menu-first")
        waitForState("first=cancelled", "second=preparing", "metadata=2")
        choose(.cancel, from: "menu-second")
        waitForState("first=cancelled", "second=cancelled", "metadata=2", "playback=0", "unexpected=0")
        XCTAssertFalse(state.label.contains("updates=0"), "The real menus were exercised during repeated model updates.")
    }

    func testFailedPreparationIsVisibleAndOneRetryTapStartsExactlyOneNewAttempt() {
        choose(.save, from: "menu-first")
        waitForState("first=preparing", "metadata=1")
        app.buttons["queue-menu-harness-fail"].tap()
        waitForState("first=failed", "metadata=1")
        XCTAssertTrue(app.buttons["queue-play-menu-first"].label.contains("Fixture save failed"))
        choose(.retry, from: "menu-first")
        waitForState("first=preparing", "metadata=2", "playback=0", "unexpected=0")
    }

    private var state: XCUIElement { app.staticTexts["queue-menu-harness-state"] }

    private enum Command: String {
        case save, retry, cancel

        var label: String {
            switch self {
            case .save: return "Save to iPhone"
            case .retry: return "Retry save to iPhone"
            case .cancel: return "Cancel save"
            }
        }
    }

    private func choose(_ action: Command, from id: String, file: StaticString = #filePath, line: UInt = #line) {
        let menu = app.buttons["queue-actions-" + id]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertTrue(menu.isHittable, file: file, line: line)
        XCTAssertGreaterThanOrEqual(menu.frame.width, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(menu.frame.height, 44, file: file, line: line)
        let playback = app.buttons["queue-play-" + id]
        XCTAssertLessThanOrEqual(playback.frame.maxX, menu.frame.minX, "Menu and playback targets must not overlap.", file: file, line: line)
        menu.tap() // Exactly one attempt: retrying here would conceal the reported bug.
        // Stable command identity avoids binding the query to an SF Symbol
        // shared by Save and Move to bottom when UIKit reparents the menu.
        let command = app.buttons["queue-menu-\(action.rawValue)-\(id)"]
        var commandFrame: CGRect?
        var applicationFrame: CGRect?
        let visibleFrame = NSPredicate { [weak self] _, _ in
            guard let app = self?.app, command.exists else { return false }
            let frame = command.frame
            let bounds = app.frame
            guard [frame.minX, frame.minY, frame.width, frame.height,
                   bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy(\.isFinite),
                  frame.width > 0, frame.height > 0, bounds.contains(frame) else { return false }
            commandFrame = frame
            applicationFrame = bounds
            return true
        }
        let result = XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: visibleFrame, object: nil)], timeout: 5)
        XCTAssertEqual(result, .completed, "Menu command must have a visible finite frame.", file: file, line: line)
        guard result == .completed, let commandFrame, let applicationFrame else { return }
        XCTAssertEqual(command.label, action.label, file: file, line: line)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Visible menu: \(action.label) for \(id)"
        attachment.lifetime = .keepAlways
        add(attachment)
        // SwiftUI's reparented menu can expose a valid frame with an invalid AX
        // activation point. Use one real touch at its measured center, never a
        // failed element tap followed by a retry or direct action invocation.
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: commandFrame.midX - applicationFrame.minX,
            dy: commandFrame.midY - applicationFrame.minY)).tap()
    }

    private func waitForState(_ values: String..., file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate { [weak self] _, _ in
            guard let text = self?.state.label else { return false }
            return values.allSatisfy(text.contains)
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 5)
        XCTAssertEqual(result, .completed, "Expected \(values); actual \(state.label)", file: file, line: line)
    }
}
