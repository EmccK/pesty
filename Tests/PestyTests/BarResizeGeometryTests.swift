import XCTest
@testable import Pesty

final class BarResizeGeometryTests: XCTestCase {
    private let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let visibleFrame = CGRect(x: 0, y: 60, width: 1440, height: 815)

    /// Matches Paste 7.0.5: the outer panel spans the full display width and
    /// sits flush with the physical bottom edge (`minY`), while the glass card
    /// floats 8 pt off the left, right, and bottom edges inside it.
    func testPanelSpansFullWidthAtBottomEdgeWithInsetGlass() {
        let anchor = BarResizeGeometry.anchorFrame(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            coversDock: true
        )
        XCTAssertEqual(anchor.minX, screenFrame.minX)
        XCTAssertEqual(anchor.minY, screenFrame.minY)
        XCTAssertEqual(anchor.width, screenFrame.width)
        XCTAssertEqual(anchor.maxY, visibleFrame.maxY)

        let windowFrame = BarResizeGeometry.panelFrame(for: 349, in: anchor)
        XCTAssertEqual(windowFrame.minX, screenFrame.minX)
        XCTAssertEqual(windowFrame.minY, screenFrame.minY)
        XCTAssertEqual(windowFrame.width, screenFrame.width)
        XCTAssertEqual(windowFrame.height, 349 + BarResizeGeometry.bottomInset)

        let glass = BarResizeGeometry.glassFrame(forPanelSize: windowFrame.size)
        XCTAssertEqual(glass.minX, BarResizeGeometry.sideInset)
        XCTAssertEqual(glass.minY, BarResizeGeometry.bottomInset)
        XCTAssertEqual(glass.width, screenFrame.width - BarResizeGeometry.sideInset * 2)
        XCTAssertEqual(glass.height, 349)
    }

    /// When pinned open below the Dock (`coversDock == false`), the bar anchors
    /// to `visibleFrame` instead of overlapping the Dock.
    func testPinnedModeAnchorsToVisibleFrame() {
        let anchor = BarResizeGeometry.anchorFrame(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            coversDock: false
        )
        XCTAssertEqual(anchor, visibleFrame)
    }

    /// A display narrower than the minimum panel width gives up the side
    /// margin rather than letting the bar collapse to a sliver.
    func testNarrowDisplayTradesMarginForWidth() {
        let narrow = CGRect(x: 0, y: 0, width: 460, height: 875)
        let windowFrame = BarResizeGeometry.panelFrame(for: 349, in: narrow)
        let glass = BarResizeGeometry.glassFrame(forPanelSize: windowFrame.size)

        XCTAssertEqual(glass.minX, 0)
        XCTAssertEqual(glass.width, narrow.width)
    }

    /// The bottom inset comes out of the height budget too: without it a bar
    /// dragged to the display's full height would poke 8 pt into the menu bar.
    func testTallRequestNeverEscapesTheAnchorFrame() {
        let short = CGRect(x: 0, y: 0, width: 1440, height: 700)
        let windowFrame = BarResizeGeometry.panelFrame(for: 720, in: short)

        XCTAssertEqual(windowFrame.height, 700)
        XCTAssertEqual(
            BarResizeGeometry.glassHeight(forWindowHeight: windowFrame.height),
            700 - BarResizeGeometry.bottomInset
        )
        XCTAssertLessThanOrEqual(windowFrame.maxY, short.maxY)
    }

    func testCancellingAResizeRestoresTheOriginalFrame() {
        let anchor = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let session = BarResizeSession(initialGlassHeight: 400,
                                       initialScreenY: 200,
                                       anchorFrame: anchor)

        XCTAssertEqual(session.cancelledFrame,
                       BarResizeGeometry.windowFrame(glassHeight: 400, in: anchor))
        XCTAssertEqual(session.frame(atScreenY: 260).height,
                       460 + BarResizeGeometry.bottomInset)
        XCTAssertEqual(session.finalPersistedHeight(atScreenY: 260), 460)
    }
}
