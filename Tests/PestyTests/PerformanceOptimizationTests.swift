import AppKit
import XCTest
@testable import Pesty

@MainActor
final class PerformanceOptimizationTests: XCTestCase {

    // MARK: - StripScrollGeometry

    func testStripScrollGeometryContentWidth() {
        XCTAssertEqual(StripScrollGeometry.contentWidth(itemCount: 0, cardSide: 200), 0)
        // 2 * 18 + 3 * 200 + 2 * 21 = 36 + 600 + 42 = 678
        XCTAssertEqual(
            StripScrollGeometry.contentWidth(itemCount: 3, cardSide: 200, spacing: 21, horizontalPadding: 18),
            678
        )
    }

    func testKeepVisibleDoesNotScrollWhenCardIsAlreadyOnScreen() {
        let docWidth = StripScrollGeometry.contentWidth(itemCount: 20, cardSide: 200)
        let target = StripScrollGeometry.targetOriginX(
            forIndex: 2,
            cardSide: 200,
            currentOriginX: 0,
            viewportWidth: 1000,
            documentWidth: docWidth,
            position: .keepVisible
        )
        XCTAssertNil(target)
    }

    func testKeepVisibleNudgesMinimallyToRevealTrailingCard() {
        let docWidth = StripScrollGeometry.contentWidth(itemCount: 20, cardSide: 200)
        // Card 5: minX = 18 + 5 * 221 = 1123, maxX = 1323
        // Viewport width = 1000, currentOriginX = 0 -> target = 1323 + 18 - 1000 = 341
        let target = StripScrollGeometry.targetOriginX(
            forIndex: 5,
            cardSide: 200,
            currentOriginX: 0,
            viewportWidth: 1000,
            documentWidth: docWidth,
            position: .keepVisible
        )
        XCTAssertEqual(target, 341)
    }

    func testKeepVisibleNudgesMinimallyToRevealLeadingCard() {
        let docWidth = StripScrollGeometry.contentWidth(itemCount: 20, cardSide: 200)
        // Card 2: minX = 18 + 2 * 221 = 460 -> target = 460 - 18 = 442
        let target = StripScrollGeometry.targetOriginX(
            forIndex: 2,
            cardSide: 200,
            currentOriginX: 800,
            viewportWidth: 1000,
            documentWidth: docWidth,
            position: .keepVisible
        )
        XCTAssertEqual(target, 442)
    }

    func testCenterAndRightEdgeClampToDocumentBounds() {
        let docWidth = StripScrollGeometry.contentWidth(itemCount: 10, cardSide: 200)
        let centered = StripScrollGeometry.targetOriginX(
            forIndex: 5,
            cardSide: 200,
            currentOriginX: 0,
            viewportWidth: 1000,
            documentWidth: docWidth,
            position: .center
        )
        // Card 5 center = 18 + 5 * 221 + 100 = 1223 -> 1223 - 500 = 723
        XCTAssertEqual(centered, 723)

        let rightEdgeFirst = StripScrollGeometry.targetOriginX(
            forIndex: 0,
            cardSide: 200,
            currentOriginX: 300,
            viewportWidth: 1000,
            documentWidth: docWidth,
            position: .rightEdge
        )
        XCTAssertEqual(rightEdgeFirst, 0)
    }

    // MARK: - BarWindowController proportional interruption duration

    func testProportionalDurationScalesInterruptedSlidesAndClampsFloor() {
        XCTAssertEqual(
            BarWindowController.proportionalDuration(0.20, distance: 350, fullDistance: 350),
            0.20,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            BarWindowController.proportionalDuration(0.20, distance: 175, fullDistance: 350),
            0.10,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            BarWindowController.proportionalDuration(0.20, distance: 10, fullDistance: 350),
            0.06,
            accuracy: 0.0001
        )
    }

    // MARK: - BarHover per-clip flag isolation

    func testBarHoverOnlyFlipsAffectedClipFlags() {
        let hover = BarHover.shared
        hover.set(nil)

        let a = UUID()
        let b = UUID()
        let c = UUID()
        let flagA = hover.flag(for: a)
        let flagB = hover.flag(for: b)
        let flagC = hover.flag(for: c)

        XCTAssertFalse(flagA.isHovered)
        XCTAssertFalse(flagB.isHovered)
        XCTAssertFalse(flagC.isHovered)

        hover.set(a)
        XCTAssertTrue(flagA.isHovered)
        XCTAssertFalse(flagB.isHovered)
        XCTAssertFalse(flagC.isHovered)

        hover.set(b)
        XCTAssertFalse(flagA.isHovered)
        XCTAssertTrue(flagB.isHovered)
        XCTAssertFalse(flagC.isHovered)

        hover.set(nil)
        XCTAssertFalse(flagB.isHovered)
        hover.removeFlag(for: a)
        hover.removeFlag(for: b)
        hover.removeFlag(for: c)
    }

    // MARK: - ClipEditorStats zero-allocation computation

    func testClipEditorStatsHandlesEmptyWhitespaceAndMultilineText() {
        let empty = ClipEditorStats.compute("")
        XCTAssertEqual(empty, ClipEditorStats(characters: 0, words: 0, lines: 0, hasNonWhitespace: false))

        let spaces = ClipEditorStats.compute("   \t\n  ")
        XCTAssertEqual(spaces.characters, 7)
        XCTAssertEqual(spaces.words, 0)
        XCTAssertEqual(spaces.lines, 2)
        XCTAssertFalse(spaces.hasNonWhitespace)

        let sample = ClipEditorStats.compute("hello world\r\nsecond   line\n")
        XCTAssertEqual(sample.words, 4)
        XCTAssertEqual(sample.lines, 3)
        XCTAssertTrue(sample.hasNonWhitespace)
    }

    // MARK: - PinboardSwatch & AppIconProvider caching

    func testPinboardSwatchCachesImagePerHexAndSize() {
        let first = PinboardSwatch.dot(hex: "#007AFF", size: 12)
        let second = PinboardSwatch.dot(hex: "#007AFF", size: 12)
        XCTAssertTrue(first === second)
    }

    func testAppIconProviderBandStylePrecomputesContrast() throws {
        let yellow = try XCTUnwrap(AppIconProvider.bandStyle(forHex: "#FFCC00"))
        XCTAssertTrue(yellow.needsDarkText)

        let blue = try XCTUnwrap(AppIconProvider.bandStyle(forHex: "#007AFF"))
        XCTAssertFalse(blue.needsDarkText)

        XCTAssertEqual(
            AppIconProvider.cachedBandStyle(forBundleID: nil, boardColorHex: nil),
            AppIconProvider.neutralBandStyle
        )
    }

    // MARK: - ImagePixelSize non-blocking cache

    func testImagePixelSizeCachedDoesNotTouchDiskOnMiss() {
        let url = URL(fileURLWithPath: "/tmp/pesty-nonexistent-\(UUID().uuidString).png")
        XCTAssertNil(ImagePixelSize.cached(for: url))

        let expected = CGSize(width: 1920, height: 1080)
        ImagePixelSize.store(expected, for: url)
        XCTAssertEqual(ImagePixelSize.cached(for: url), expected)
    }
}
