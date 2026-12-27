import XCTest
@testable import HikaTubeCore

final class QueueOrderingTests: XCTestCase {
    func testDropOnLowerRowMovesSourceAfterTarget() {
        XCTAssertEqual(QueueOrdering.moveForDrop("b", onto: "c", in: ["a", "b", "c"]), ["a", "c", "b"])
    }

    func testDropOnHigherRowMovesSourceBeforeTarget() {
        XCTAssertEqual(QueueOrdering.moveForDrop("d", onto: "b", in: ["a", "b", "c", "d"]), ["a", "d", "b", "c"])
    }

    func testMoveBeforeAndToEndAndBoundaries() {
        XCTAssertEqual(QueueOrdering.move("c", before: "a", in: ["a", "b", "c"]), ["c", "a", "b"])
        XCTAssertEqual(QueueOrdering.moveToEnd("a", in: ["a", "b", "c"]), ["b", "c", "a"])
        XCTAssertEqual(QueueOrdering.move("x", before: "a", in: ["a", "b"]), ["a", "b"])
        XCTAssertEqual(QueueOrdering.move("a", before: "a", in: ["a", "b"]), ["a", "b"])
        XCTAssertEqual(QueueOrdering.moveUp("a", in: ["a", "b"]), ["a", "b"])
        XCTAssertEqual(QueueOrdering.moveDown("b", in: ["a", "b"]), ["a", "b"])
    }
}
