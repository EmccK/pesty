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

    // MARK: - BarWindowController Paste-matched fixed durations & rapid reversal continuity

    func testRapidShowHideReversalsKeepPasteDurationsAndContinuousOrigin() throws {
        _ = NSApplication.shared
        let controller = BarWindowController()
        controller.layoutHidden()

        // 1. Cold open starts from off-screen with Paste's 0.15s duration and backwards fillMode.
        controller.show()
        let window = try XCTUnwrap(controller.window)
        let root = try XCTUnwrap(window.contentView as? BarRootView)
        let layer = try XCTUnwrap(root.surface.layer)

        let open1 = try XCTUnwrap(layer.animation(forKey: "position") as? CABasicAnimation)
        XCTAssertEqual(open1.duration, BarWindowController.showDuration, accuracy: 0.001)
        XCTAssertEqual(open1.fillMode, .backwards)

        // Advance mid-flight into the open slide, then interrupt with hide().
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let midOpenY = layer.presentation()?.frame.origin.y ?? 0
        controller.hide()

        let close1 = try XCTUnwrap(layer.animation(forKey: "position") as? CABasicAnimation)
        let closeFrom = try XCTUnwrap((close1.fromValue as? NSValue)?.pointValue)
        let closeTo = try XCTUnwrap((close1.toValue as? NSValue)?.pointValue)
        // Paste keeps the full 0.20s close duration even when interrupting open mid-flight.
        XCTAssertEqual(close1.duration, BarWindowController.hideDuration, accuracy: 0.001)
        XCTAssertEqual(close1.fillMode, .backwards)
        XCTAssertEqual(closeFrom.y, midOpenY, accuracy: 4.0)
        XCTAssertEqual(closeTo.y, -window.frame.height, accuracy: 0.5)

        // Advance mid-flight into the close slide, then interrupt with show() again.
        RunLoop.current.run(until: Date().addingTimeInterval(0.07))
        let midCloseY = layer.presentation()?.frame.origin.y ?? -window.frame.height
        controller.show()

        let open2 = try XCTUnwrap(layer.animation(forKey: "position") as? CABasicAnimation)
        let open2From = try XCTUnwrap((open2.fromValue as? NSValue)?.pointValue)
        let open2To = try XCTUnwrap((open2.toValue as? NSValue)?.pointValue)
        // Paste keeps the full 0.15s open duration (never compresses to 0.06s)
        // and reverses smoothly from the live on-screen position instead of jumping to -H.
        XCTAssertEqual(open2.duration, BarWindowController.showDuration, accuracy: 0.001)
        XCTAssertEqual(open2.fillMode, .backwards)
        XCTAssertEqual(open2From.y, midCloseY, accuracy: 4.0)
        XCTAssertGreaterThan(open2From.y, -window.frame.height + 10)
        XCTAssertEqual(open2To.y, 0, accuracy: 0.5)

        controller.forceHide()
    }

    func testPrepareForBarPresentationSkipsRedundantDateAndScrollUpdates() {
        let store = ClipboardStore.shared
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        store.prepareForBarPresentation(now: t0, refreshDateThreshold: 0, resetScroll: true)
        let tokenAfterReset = store.barPresentationToken
        let dateAfterReset = store.presentationDate

        // Immediate rapid re-open within threshold with resetScroll: false keeps both stable.
        store.prepareForBarPresentation(now: t0.addingTimeInterval(0.3), refreshDateThreshold: 5, resetScroll: false)
        XCTAssertEqual(store.barPresentationToken, tokenAfterReset)
        XCTAssertEqual(store.presentationDate, dateAfterReset)

        // Once the threshold passes, presentationDate refreshes cleanly.
        let tLater = t0.addingTimeInterval(10)
        store.prepareForBarPresentation(now: tLater, refreshDateThreshold: 5, resetScroll: false)
        XCTAssertEqual(store.barPresentationToken, tokenAfterReset)
        XCTAssertEqual(store.presentationDate, tLater)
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

    // MARK: - Menu bar icon click auto-hide bounce guard

    func testStatusItemAutoHideGuardConsumesMatchingClickOnceAndExpires() {
        let controller = AppController.shared
        _ = controller.consumeStatusItemAutoHide(now: 1000)

        controller.noteBarAutoHiddenByStatusItemClick(now: 100.0)
        // Matching leftMouseUp within the click window is consumed once...
        XCTAssertTrue(controller.consumeStatusItemAutoHide(now: 100.08))
        // ...so an immediate second click re-opens normally.
        XCTAssertFalse(controller.consumeStatusItemAutoHide(now: 100.12))

        // An unconsumed mouseDown (e.g. user dragged off the status icon) expires cleanly.
        controller.noteBarAutoHiddenByStatusItemClick(now: 200.0)
        XCTAssertFalse(controller.consumeStatusItemAutoHide(now: 201.0))
    }

    // MARK: - BarWindowController slide animation regression guard

    func testShowAfterLayoutHiddenAnimatesFromOffscreenNotZero() throws {
        _ = NSApplication.shared
        let controller = BarWindowController()
        controller.layoutHidden()
        controller.show()

        let window = try XCTUnwrap(controller.window)
        let root = try XCTUnwrap(window.contentView as? BarRootView)
        let anim = try XCTUnwrap(root.surface.layer?.animation(forKey: "position") as? CABasicAnimation)
        let from = try XCTUnwrap((anim.fromValue as? NSValue)?.pointValue)
        let to = try XCTUnwrap((anim.toValue as? NSValue)?.pointValue)

        XCTAssertEqual(from.y, -window.frame.height, accuracy: 0.5)
        XCTAssertEqual(to.y, 0, accuracy: 0.5)
        XCTAssertEqual(anim.duration, 0.15, accuracy: 0.001)

        controller.forceHide()
    }
}
