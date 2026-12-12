import CoreGraphics

/// Pure sizing rules shared by the Paste Bar's persisted preference and its
/// live-resize interaction.
enum BarResizeGeometry {
    /// Paste's own bar measures 337 pt tall, which leaves its square cards at
    /// 252 pt. Pesty spends a little more height on the top bar, so the default
    /// is raised a notch — with the current chrome (a 48 pt top bar over the
    /// strip's 12 and 27 pt padding) 349 pt lands the cards on 262 pt. Landing
    /// on Paste's exact 252 would put the default at 339.
    static let defaultHeight = 349.0
    static let minimumHeight = 300.0
    static let maximumHeight = 720.0

    /// Returns a value which is safe to persist independently of the display
    /// the bar happens to be shown on.
    static func normalizedPersistedHeight(_ height: Double) -> Double {
        guard height.isFinite else { return defaultHeight }
        return min(maximumHeight, max(minimumHeight, height))
    }

    /// Paste floats its glass surface 8 pt off the left, right, and bottom edges
    /// *inside* a full-width window anchored to the bottom edge of the screen.
    /// Keeping the window itself flush with the bottom edge lets the glass card
    /// slide cleanly out of and back into the physical screen bezel instead of
    /// clipping along an invisible line 8 pt up in mid-air.
    static let sideInset: CGFloat = 8
    static let bottomInset: CGFloat = 8

    /// Narrow displays trade margin for width rather than collapsing the bar.
    private static let minimumPanelWidth: CGFloat = 480

    /// Horizontal inset applied inside the sliding surface on a display of `width`.
    static func effectiveSideInset(forDisplayWidth width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return 0 }
        return min(sideInset, max(0, (width - minimumPanelWidth) / 2))
    }

    /// The screen region the bar anchors to.
    ///
    /// When `coversDock` is true (default, matching Paste's `.mainMenu`-level
    /// panel), the window spans the full screen width from the physical bottom
    /// edge (`screenFrame.minY`) up to the bottom of the menu bar
    /// (`visibleFrame.maxY`), so the slide enters and exits right at the display
    /// bezel over the Dock. When pinned open below the Dock (`coversDock == false`),
    /// it stays inside `visibleFrame`.
    static func anchorFrame(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        coversDock: Bool
    ) -> CGRect {
        guard coversDock else { return visibleFrame }
        let topLimit = max(screenFrame.minY, visibleFrame.maxY)
        return CGRect(
            x: screenFrame.minX,
            y: screenFrame.minY,
            width: screenFrame.width,
            height: topLimit - screenFrame.minY
        )
    }

    /// Applies the portable preference range first, then caps the result to
    /// the usable glass height of the target display. The bottom inset lives
    /// inside the window below the glass, so it comes out of the height budget.
    static func effectiveHeight(
        for requestedHeight: Double,
        in anchorFrame: CGRect
    ) -> CGFloat {
        let displayHeight = anchorFrame.height
        guard displayHeight.isFinite, displayHeight > 0 else { return 0 }
        let usableHeight = max(0, displayHeight - bottomInset)
        return min(CGFloat(normalizedPersistedHeight(requestedHeight)), usableHeight)
    }

    /// The outer window frame for a given visible glass `height`: full anchor
    /// width, flush with `anchorFrame.minY`, tall enough to hold the glass plus
    /// the bottom inset.
    static func windowFrame(glassHeight: CGFloat, in anchorFrame: CGRect) -> CGRect {
        let clampedGlass = max(0, min(glassHeight, max(0, anchorFrame.height - bottomInset)))
        return CGRect(
            x: anchorFrame.minX,
            y: anchorFrame.minY,
            width: anchorFrame.width,
            height: clampedGlass + bottomInset
        )
    }

    /// Produces the complete bottom-docked outer window frame for a display.
    static func panelFrame(
        for requestedHeight: Double,
        in anchorFrame: CGRect
    ) -> CGRect {
        windowFrame(
            glassHeight: effectiveHeight(for: requestedHeight, in: anchorFrame),
            in: anchorFrame
        )
    }

    /// The sliding surface fills the outer window when fully presented.
    static func presentedContentFrame(panelSize: CGSize) -> CGRect {
        CGRect(x: 0, y: 0, width: panelSize.width, height: panelSize.height)
    }

    /// Where the rounded glass card sits inside the sliding surface: inset by
    /// `sideInset` on left/right and `bottomInset` at the bottom, flush at the
    /// top (`top: 0`), matching Paste 7.0.5's `MainView` layout.
    static func glassFrame(forPanelSize panelSize: CGSize) -> CGRect {
        let inset = effectiveSideInset(forDisplayWidth: panelSize.width)
        return CGRect(
            x: inset,
            y: bottomInset,
            width: max(0, panelSize.width - inset * 2),
            height: max(0, panelSize.height - bottomInset)
        )
    }

    /// Converts an outer window height back to the persisted glass height.
    static func glassHeight(forWindowHeight windowHeight: CGFloat) -> CGFloat {
        max(0, windowHeight - bottomInset)
    }
}

/// Immutable state captured at mouse-down so live resizing does not feed the
/// moving panel geometry back into the drag calculation.
struct BarResizeSession: Equatable {
    let initialGlassHeight: CGFloat
    let initialScreenY: CGFloat
    let anchorFrame: CGRect

    init(
        initialGlassHeight: CGFloat,
        initialScreenY: CGFloat,
        anchorFrame: CGRect
    ) {
        self.anchorFrame = anchorFrame
        self.initialGlassHeight = BarResizeGeometry.effectiveHeight(
            for: Double(initialGlassHeight),
            in: anchorFrame
        )
        self.initialScreenY = initialScreenY
    }

    /// Global macOS screen coordinates increase upward, so upward pointer
    /// travel adds to the bar height and downward travel subtracts from it.
    func height(atScreenY screenY: CGFloat) -> CGFloat {
        guard initialScreenY.isFinite, screenY.isFinite else {
            return initialGlassHeight
        }
        let requestedHeight = initialGlassHeight + (screenY - initialScreenY)
        return BarResizeGeometry.effectiveHeight(
            for: Double(requestedHeight),
            in: anchorFrame
        )
    }

    func frame(atScreenY screenY: CGFloat) -> CGRect {
        BarResizeGeometry.windowFrame(glassHeight: height(atScreenY: screenY), in: anchorFrame)
    }

    /// The portable value to write only after a successful drag completes.
    func finalPersistedHeight(atScreenY screenY: CGFloat) -> Double {
        BarResizeGeometry.normalizedPersistedHeight(
            Double(height(atScreenY: screenY))
        )
    }

    var cancelledHeight: CGFloat { initialGlassHeight }

    var cancelledFrame: CGRect {
        BarResizeGeometry.windowFrame(glassHeight: initialGlassHeight, in: anchorFrame)
    }
}
