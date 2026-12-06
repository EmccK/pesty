import AppKit
import XCTest
@testable import Pesty

/// The strip scrolls sideways and a wheel scrolls up and down, so the bar turns
/// wheel events onto the strip's axis before the scroll view sees them.
@MainActor
final class WheelEventTests: XCTestCase {
    private func scroll(units: CGScrollEventUnit, vertical: Int32, horizontal: Int32 = 0) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2,
                                          wheel1: vertical, wheel2: horizontal, wheel3: 0))
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    func testANotchedWheelIsTurnedOntoTheStripsAxis() throws {
        let turned = BarWindowController.horizontalized(try scroll(units: .line, vertical: -3))

        XCTAssertEqual(turned.scrollingDeltaX, -3)
        XCTAssertEqual(turned.scrollingDeltaY, 0)
        XCTAssertFalse(turned.hasPreciseScrollingDeltas)
    }

    func testAPreciseScrollKeepsItsDistance() throws {
        let turned = BarWindowController.horizontalized(try scroll(units: .pixel, vertical: -37))

        XCTAssertEqual(turned.scrollingDeltaX, -37)
        XCTAssertEqual(turned.scrollingDeltaY, 0)
        XCTAssertTrue(turned.hasPreciseScrollingDeltas)
    }

    func testANotchedWheelIsTurnedAndLeftToTheScrollView() throws {
        XCTAssertEqual(BarWindowController.wheelRoute(for: try scroll(units: .line, vertical: -3)), .turn)
    }

    /// A trackpad, or a wheel smoothed by a utility such as Mos, arrives as a
    /// gesture. The scroll view reads the rest of a gesture where no monitor
    /// can turn it, so these have to move the strip directly.
    func testAStreamOfPointDeltasMovesTheStripDirectly() throws {
        let smoothed = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                             wheel1: -1, wheel2: 0, wheel3: 0))
        smoothed.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -12)
        smoothed.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        smoothed.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1)
        smoothed.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)

        XCTAssertEqual(BarWindowController.wheelRoute(for: try XCTUnwrap(NSEvent(cgEvent: smoothed))), .moveStrip)
        XCTAssertEqual(BarWindowController.wheelRoute(for: try scroll(units: .pixel, vertical: -37)), .moveStrip)
    }

    func testAMostlyHorizontalScrollIsLeftAlone() throws {
        XCTAssertEqual(BarWindowController.wheelRoute(for: try scroll(units: .pixel, vertical: -4, horizontal: 30)),
                       .leaveAlone)
        XCTAssertEqual(BarWindowController.wheelRoute(for: try scroll(units: .line, vertical: 0, horizontal: 2)),
                       .leaveAlone)
    }
}
