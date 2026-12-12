import AppKit
import SwiftUI

final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if AppController.shared.handleBarCommandShortcut(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// The first place a click can be observed, before SwiftUI's gesture
    /// recognizers see it.
    ///
    /// Selection is handled here rather than with a tap gesture because a
    /// single tap sharing a view with `onTapGesture(count: 2)` cannot fire
    /// until the system double-click interval expires — measured as a 350 ms
    /// gap between mouse-up and the selection. `NSEvent.clickCount` settles
    /// the question immediately: 1 selects, 2 pastes.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown else {
            super.sendEvent(event)
            return
        }
        // Anything the strip does not claim — a search field, the pinboard
        // row, the traffic-button area — must keep its normal behaviour, so
        // only a click that lands on a card is consumed. Everything else is
        // forwarded, and the one piece of state this handler owns outside the
        // strip is whether the search field should still be open.
        let point = windowPoint(of: event)
        let store = ClipboardStore.shared
        let router = BarClickRouter.shared
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        func trace(_ action: String) {
            router.trace(
                point: point,
                raw: event.locationInWindow,
                clickCount: event.clickCount,
                flags: flags,
                isVisible: { store.visibleIndex(of: $0) != Int.max },
                action: action
            )
        }

        guard let clipID = router.clipID(atWindowPoint: point, forceRefresh: true) else {
            // Not a card. A click on the panel's dead space puts the row back
            // the way it rests: Paste's expanded field is a transient mode, so
            // clicking away from it collapses it rather than leaving a
            // half-width field parked over the strip. The field and the source
            // row are excluded because they own their own clicks - collapsing
            // under the pointer would slide the tab the user is about to hit
            // out from under the mouse before mouse-up could complete it.
            let onChrome = router.isOnChrome(point)
            if !onChrome { AppController.shared.collapseBarSearch() }
            trace(onChrome ? "miss chrome" : "miss")
            super.sendEvent(event)
            return
        }

        guard let item = store.visibleItem(withID: clipID) else {
            trace("miss \(clipID.uuidString) not visible")
            super.sendEvent(event)
            return
        }

        // Control-click belongs to the context menu. The drag source still
        // needs the event, so every branch except double-click forwards it.
        if flags.contains(.control) {
            trace("context-menu \(clipID.uuidString)")
            super.sendEvent(event)
            return
        }
        if flags.contains(.command) {
            store.toggleSelection(clipID)
            trace("toggle \(clipID.uuidString) multi=\(store.multiSelectedIDs.count) selected=\(store.selectedID?.uuidString ?? "-")")
            super.sendEvent(event)
            return
        }
        if flags.contains(.shift) {
            store.extendSelection(to: clipID)
            trace("extend \(clipID.uuidString) multi=\(store.multiSelectedIDs.count) selected=\(store.selectedID?.uuidString ?? "-")")
            super.sendEvent(event)
            return
        }

        if event.clickCount >= 2 {
            store.select(clipID)
            trace("double-click paste \(clipID.uuidString)")
            AppController.shared.pasteItem(item)
            return
        }

        let before = store.selectedID
        let multiBefore = store.multiSelectedIDs.count
        store.select(clipID)
        let noop = before == clipID && multiBefore == 0
        trace(noop ? "select noop \(clipID.uuidString)" : "select \(clipID.uuidString)")

        // The event still goes through so `ScrollView` keeps its own gesture
        // state; the selection has already landed, which is the part that was
        // being waited on.
        super.sendEvent(event)
    }

    /// The event's location in the same space `CardBackdropView` reports.
    ///
    /// SwiftUI's `.global` space for a view inside a window places the origin at
    /// the window's top left with y growing downward; `locationInWindow` uses
    /// AppKit's bottom-left origin with y growing upward. Flipping here keeps a
    /// single conversion in one place instead of asking the layout again.
    private func windowPoint(of event: NSEvent) -> CGPoint {
        CGPoint(x: event.locationInWindow.x,
                y: frame.height - event.locationInWindow.y)
    }
}

/// The panel's content view. It stays where it is and the bar's surface slides
/// inside it, so the slide can never be seen outside the window.
///
/// It is where the panel deals with the pointer as a whole: which card it is
/// over (see `BarHover`), and which cursor updates are worth acting on.
///
/// Every cursor update in the panel passes through here on its way up, which
/// makes it the one place to drop the redundant ones. AppKit re-evaluates
/// the cursor in each display cycle in which something under the pointer moved
/// - every frame of a scroll - and the evaluation ends with
/// `NSCursor.arrow.set()` whether or not the arrow is already up. That is
/// normally cheap. With the pointer enlarged in Accessibility settings it
/// regenerates and re-registers the cursor image each time, which measured at
/// 15-19 ms on the Mac this was found on: a whole frame, on every frame. So a
/// request for the arrow is dropped while the arrow is known to be showing.
/// The search field and the resize edge set their own cursors without coming
/// through here, and `NSCursor.current` stops being the arrow as soon as
/// either does.
final class BarRootView: NSView {
    let surface: NSView
    weak var cachedStripScrollView: NSScrollView?
    private var pointerArea: NSTrackingArea?
    /// Set whenever something outside the panel may have changed the cursor:
    /// the pointer left, or the panel lost and regained key status.
    private var arrowNeedsSet = true
    /// Coalesced hover resync while the strip is scrolling: instead of creating
    /// and cancelling a timer on every 120 Hz scroll frame, record the latest
    /// scroll timestamp and check once when the single scheduled timer fires.
    private var lastScrollTime: CFTimeInterval = 0
    private var hoverResyncWorkItem: DispatchWorkItem?
    private static let hoverResyncDelay: CFTimeInterval = 0.12

    init(surface: NSView) {
        self.surface = surface
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(surface)
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipViewDidScroll(_:)),
            name: NSView.boundsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func invalidateCursor() {
        arrowNeedsSet = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard pointerArea == nil else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        pointerArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hover(at: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        hover(at: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        arrowNeedsSet = true
        BarHover.shared.set(nil)
    }

    /// Hover as the pointer's resting place says it should be: used when the
    /// bar has just come up under a pointer that never moved.
    func syncHoverToPointer() {
        guard let window else { return }
        let point = window.mouseLocationOutsideOfEventStream
        guard window.isVisible, bounds.contains(convert(point, from: nil)) else {
            BarHover.shared.set(nil)
            return
        }
        hover(at: point)
    }

    func clearHover() {
        hoverResyncWorkItem?.cancel()
        hoverResyncWorkItem = nil
        BarHover.shared.set(nil)
    }

    private func hover(at point: NSPoint) {
        guard hoverResyncWorkItem == nil, let window else { return }
        let fromTop = CGPoint(x: point.x, y: window.frame.height - point.y)
        BarHover.shared.set(BarClickRouter.shared.clipID(atWindowPoint: fromTop))
    }

    @objc private func clipViewDidScroll(_ note: Notification) {
        // The strip is also put back to its start while the bar is hidden.
        guard let window, window.isVisible, (note.object as? NSView)?.window === window else { return }
        BarClickRouter.shared.markFramesDirty()
        lastScrollTime = CACurrentMediaTime()
        if hoverResyncWorkItem == nil {
            scheduleHoverResync(after: Self.hoverResyncDelay)
        }
    }

    private func scheduleHoverResync(after delay: CFTimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let remaining = Self.hoverResyncDelay - (CACurrentMediaTime() - self.lastScrollTime)
            if remaining > 0.005 {
                self.scheduleHoverResync(after: remaining)
                return
            }
            self.hoverResyncWorkItem = nil
            self.syncHoverToPointer()
        }
        hoverResyncWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    override func cursorUpdate(with event: NSEvent) {
        if !arrowNeedsSet, window?.isKeyWindow == true, NSCursor.current === NSCursor.arrow { return }
        super.cursorUpdate(with: event)
        arrowNeedsSet = NSCursor.current !== NSCursor.arrow
    }
}

@MainActor
final class BarWindowController: NSWindowController, NSWindowDelegate {

    /// Where the bar is in its show/hide cycle.
    ///
    /// This is the authoritative answer to "is the bar up?". `NSWindow.isVisible` used
    /// to serve that role, but it only returns to false inside an animation completion
    /// handler, and AppKit drops those handlers when a later animation supersedes them
    /// on the same property. One missed `orderOut` left the panel permanently
    /// "visible", so every hotkey press routed to `hide()` and the bar never came back
    /// until the app was relaunched. That is issue #64.
    private enum Phase: Equatable {
        case hidden
        case showing(Int)
        case shown
        case hiding(Int)
    }

    private var phase: Phase = .hidden
    private var epoch = 0
    private let searchBridge = BarSearchFieldBridge()
    private let root: BarRootView
    private var targetVisibleFrame: NSRect?
    private var resizeSession: BarResizeSession?
    /// The show that has ordered the panel front and is waiting for the window
    /// server to put it on screen before sliding the surface up.
    private var awaitingScreen: Int?
    private var settleBackstop: DispatchWorkItem?
    private var revealBackstopWorkItem: DispatchWorkItem?

    /// True while the bar is up or on its way up. `AppController.toggleBar` asks this
    /// instead of `window.isVisible`.
    var isPresented: Bool {
        switch phase {
        case .showing, .shown: return true
        case .hidden, .hiding: return false
        }
    }

    // Paste's own transition, read out of its binary: 0.15 s up on a curve
    // that covers most of the distance in the first three frames, 0.2 s down
    // on ease-in-ease-out.
    private static let showDuration: TimeInterval = 0.15
    private static let hideDuration: TimeInterval = 0.2
    private static let reduceMotionDuration: TimeInterval = 0.12
    private static let minInterruptedDuration: TimeInterval = 0.06
    private static let showTiming = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1.0)
    private static let revealBackstop: TimeInterval = 0.3
    private static let hideTiming = CAMediaTimingFunction(name: .easeInEaseOut)
    private static let reduceMotionTiming = CAMediaTimingFunction(name: .easeOut)

    /// Scales a slide duration to the remaining distance when a show/hide
    /// interrupts the opposite transition mid-flight, preserving consistent
    /// physical velocity instead of stretching a tiny travel over the full time.
    static func proportionalDuration(_ fullDuration: TimeInterval,
                                     distance: CGFloat,
                                     fullDistance: CGFloat) -> TimeInterval {
        guard fullDistance > 1 else { return fullDuration }
        let fraction = min(1.0, max(0.0, Double(abs(distance) / fullDistance)))
        guard fraction < 0.999 else { return fullDuration }
        return max(minInterruptedDuration, fullDuration * fraction)
    }

    init() {
        let panel = BarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        panel.isFloatingPanel = true
        panel.level = .modalPanel
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovable = false
        // Without this a stray close() would deallocate the panel and leave `window`
        // nil, which is another way to never show the bar again.
        panel.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: BarView(searchBridge: searchBridge))
        let surface: NSView
        if #available(macOS 26.0, *) {
            let glassContent = NSView()
            content.translatesAutoresizingMaskIntoConstraints = false
            glassContent.addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: glassContent.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: glassContent.trailingAnchor),
                content.topAnchor.constraint(equalTo: glassContent.topAnchor),
                // The glass fills the window exactly: Paste's panel rounds all
                // four of its own corners, so the glass must draw them in view
                // instead of parking its lower curve below the window edge.
                content.bottomAnchor.constraint(equalTo: glassContent.bottomAnchor),
            ])

            let glass = NSGlassEffectView()
            glass.contentView = glassContent
            glass.cornerRadius = Theme.cornerRadius
            glass.tintColor = Theme.panelGlassTint
            glass.style = .regular
            surface = glass
            panel.hasShadow = false
        } else {
            // The HUD material is always dark, so pin the appearance dark:
            // the adaptive Theme tokens would otherwise resolve to their light
            // variants in light system mode and vanish against the HUD.
            panel.appearance = NSAppearance(named: .darkAqua)
            surface = content
        }
        root = BarRootView(surface: surface)
        panel.contentView = root
        super.init(window: panel)
        panel.delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(storeDidSave),
            name: .pestyStoreDidSave, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    private var wheelMonitor: Any?

    /// What the bar does with one scroll event.
    enum WheelRoute: Equatable {
        /// Already sideways, or nothing to turn: the scroll view's own business.
        case leaveAlone
        /// A notched wheel. The event is turned onto the strip's axis and
        /// handed on, so the scroll view runs the system's smooth scrolling.
        case turn
        /// A stream of point deltas: a trackpad, or a wheel that a smoothing
        /// utility such as Mos has already turned into one. The strip is moved
        /// by the delta directly.
        case moveStrip
    }

    /// A wheel is vertical by nature and the strip only scrolls sideways, so a
    /// vertical scroll is bent onto the strip's axis. How depends on the event.
    ///
    /// A plain wheel notch is turned and passed on, which is what Paste's own
    /// scroll view does: the scroll view then animates it, where moving the
    /// strip by hand jumped it a notch at a time.
    ///
    /// A gesture cannot go that way. With its events turned one by one, the
    /// scroll view moved for the first few of a gesture and not at all for its
    /// momentum, so a trackpad - or a wheel behind Mos, which posts gestures -
    /// barely scrolled the strip. Those events already arrive as small
    /// per-frame deltas, so they are applied to the strip as they come.
    static func wheelRoute(for event: NSEvent) -> WheelRoute {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return .leaveAlone }
        return event.hasPreciseScrollingDeltas ? .moveStrip : .turn
    }

    private func startWheelMonitor() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            switch Self.wheelRoute(for: event) {
            case .leaveAlone:
                return event
            case .turn:
                return Self.horizontalized(event)
            case .moveStrip:
                return self.moveStrip(by: event.scrollingDeltaY, at: event.locationInWindow) ? nil : event
            }
        }
    }

    private func stopWheelMonitor() {
        guard let wheelMonitor else { return }
        NSEvent.removeMonitor(wheelMonitor)
        self.wheelMonitor = nil
    }

    /// The same scroll with its vertical travel moved to the horizontal axis.
    static func horizontalized(_ event: NSEvent) -> NSEvent {
        guard let turned = event.cgEvent?.copy() else { return event }
        let lines = turned.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let fixed = turned.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let points = turned.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        // The line delta goes first: writing it recomputes the other two.
        turned.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lines)
        turned.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        turned.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fixed)
        turned.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: points)
        return NSEvent(cgEvent: turned) ?? event
    }

    /// Scrolls the strip under `windowPoint` by `delta` points. False when
    /// there is nothing there to scroll, or it is already at that end.
    private func moveStrip(by delta: CGFloat, at windowPoint: NSPoint) -> Bool {
        guard let scrollView = horizontalScrollView(at: windowPoint),
              let document = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        let limit = max(0, document.frame.width - clip.bounds.width)
        let target = min(max(0, clip.bounds.origin.x - delta), limit)
        guard target != clip.bounds.origin.x else { return false }
        clip.scroll(to: NSPoint(x: target, y: clip.bounds.origin.y))
        scrollView.reflectScrolledClipView(clip)
        return true
    }

    /// The scroll view under the pointer. Fast-paths the main card strip via a
    /// cached weak reference so 120 Hz trackpad/wheel streams avoid walking the
    /// full view hierarchy on every event; falls back to hit-testing for other
    /// scroll views such as the pinboard tab row.
    private func horizontalScrollView(at windowPoint: NSPoint) -> NSScrollView? {
        let localPoint = root.convert(windowPoint, from: nil)
        if let cached = root.cachedStripScrollView, cached.window === window {
            let stripRect = cached.convert(cached.bounds, to: root)
            if stripRect.contains(localPoint) { return cached }
        }
        var view = root.hitTest(localPoint)
        while let current = view {
            if let scrollView = current as? NSScrollView {
                if scrollView.contentView.bounds.width > scrollView.contentView.bounds.height,
                   scrollView.frame.height > Theme.topBarHeight {
                    root.cachedStripScrollView = scrollView
                }
                return scrollView
            }
            view = current.superview
        }
        return nil
    }

    /// The screen the bar should slide up from: the one under the pointer.
    ///
    /// `NSRect.contains` excludes a rect's max edges, so a pointer sitting exactly on
    /// the boundary between two displays matches none of them. Displays of differing
    /// sizes also leave unreachable gaps in the global coordinate space. Both cases
    /// used to fall through to `NSScreen.main`, which is the screen holding the *key
    /// window* — not the one the pointer is on — so the bar surfaced on the wrong
    /// display. Hit-test with `NSMouseInRect`, then fall back to the nearest screen.
    private static func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let hit = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return hit
        }
        return NSScreen.screens.min { a, b in
            distanceSquared(from: a.frame, to: mouse) < distanceSquared(from: b.frame, to: mouse)
        }
    }

    private static func distanceSquared(from rect: NSRect, to point: NSPoint) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    /// Bumps the transition counter so any completion still in flight becomes stale.
    private func beginTransition() -> Int {
        settleBackstop?.cancel()
        settleBackstop = nil
        revealBackstopWorkItem?.cancel()
        revealBackstopWorkItem = nil
        epoch &+= 1
        return epoch
    }

    /// Runs `body` exactly once for the transition identified by `token`, and never for
    /// a transition that has already been superseded.
    ///
    /// Both the animation completion handler and a backstop timer call through here.
    /// The timer is what actually guarantees progress - AppKit drops completion handlers
    /// when a later animation replaces them, and relying on one to run was the original
    /// bug. Bumping `epoch` on settle makes the second caller for the same token a no-op.
    private func settle(_ token: Int, _ body: () -> Void) {
        guard epoch == token else { return }
        settleBackstop?.cancel()
        settleBackstop = nil
        epoch &+= 1
        body()
    }

    func show() {
        guard let panel = window else { return }
        guard let screen = Self.targetScreen() else { return }
        let targetLevel: NSWindow.Level = Settings.shared.hideOnClickOutside ? .modalPanel : .floating
        if panel.level != targetLevel { panel.level = targetLevel }
        let vf = screen.visibleFrame
        let onScreen = BarResizeGeometry.panelFrame(
            for: Settings.shared.barHeight,
            in: vf
        )
        targetVisibleFrame = vf
        resizeSession = nil

        // The panel stays parked at its final frame and the surface slides up *inside*
        // it. Animating the window frame itself is not safe on multi-display setups:
        // the old staging rect (vf.minY - height) is only genuinely off-screen when
        // nothing sits below the target display. With displays stacked vertically it
        // lands on the neighbouring screen, so the bar appeared there in full and then
        // flew across the bezel. A view clipped to the window can never escape it.
        let presented = BarResizeGeometry.presentedContentFrame(panelSize: onScreen.size)
        let interrupting = isInTransition
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        freezeSurface()
        if panel.frame != onScreen {
            panel.setFrame(onScreen, display: false)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if reduceMotion {
            if root.surface.frame != presented {
                root.surface.frame = presented
            }
            if !interrupting {
                panel.alphaValue = 0
            }
        } else {
            if panel.alphaValue != 1 { panel.alphaValue = 1 }
            if !interrupting {
                let offscreen = presented.offsetBy(dx: 0, dy: -presented.height)
                if root.surface.frame.size == offscreen.size {
                    root.surface.setFrameOrigin(offscreen.origin)
                } else {
                    root.surface.frame = offscreen
                }
            }
        }
        CATransaction.commit()

        let token = beginTransition()
        phase = .showing(token)
        ClipboardStore.shared.setBarVisible(true)

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        startWheelMonitor()

        // The slide starts once the panel is on screen, not now. The window
        // server takes 25-50 ms to show a window that has just been ordered
        // front (over 80 ms the first time), and the slide's clock would run
        // through that: the curve covers most of the distance in its first
        // 50 ms, so the bar used to turn up already nearly in place. Until
        // then the surface is parked below the window and nothing shows.
        awaitingScreen = token
        if panel.occlusionState.contains(.visible) {
            reveal(token)
        } else {
            // The notification is otherwise the only thing that starts the
            // slide; were it ever dropped, the bar would never come up.
            let backstop = DispatchWorkItem { [weak self] in
                self?.reveal(token)
            }
            revealBackstopWorkItem = backstop
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealBackstop, execute: backstop)
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let token = awaitingScreen, window?.occlusionState.contains(.visible) == true else { return }
        reveal(token)
    }

    /// Slides the surface up for the show identified by `token`, once.
    private func reveal(_ token: Int) {
        guard awaitingScreen == token, phase == .showing(token), let panel = window else { return }
        awaitingScreen = nil
        revealBackstopWorkItem?.cancel()
        revealBackstopWorkItem = nil

        let finish: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.settle(token) {
                self.phase = .shown
                BarClickRouter.shared.markFramesDirty()
                // The surface was below the window when the shadow was last
                // worked out. Skip when the panel draws no AppKit shadow (macOS 26+ glass).
                if panel.hasShadow { panel.invalidateShadow() }
                self.root.syncHoverToPointer()
                // The panel can lose key focus while it is still animating up, and
                // windowDidResignKey ignores that because the bar is not .shown yet.
                // Catch it here so the bar does not sit on screen unfocused forever.
                if Settings.shared.hideOnClickOutside,
                   panel.isVisible, !panel.isKeyWindow, !AppController.shared.suppressAutoHide {
                    AppController.shared.hideBar()
                }
            }
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            fade(panel: panel, to: 1, duration: Self.reduceMotionDuration, then: finish)
            return
        }

        let presented = BarResizeGeometry.presentedContentFrame(panelSize: panel.frame.size)
        let distance = presented.origin.y - root.surface.frame.origin.y
        let duration = Self.proportionalDuration(Self.showDuration,
                                                 distance: distance,
                                                 fullDistance: presented.height)
        slide(to: presented, duration: duration, timing: Self.showTiming, then: finish)
    }

    func hide() {
        guard let panel = window else { return }
        guard isPresented else { return }
        stopWheelMonitor()
        cancelBarResize()
        freezeSurface()
        root.clearHover()
        awaitingScreen = nil

        let token = beginTransition()
        phase = .hiding(token)
        let presented = BarResizeGeometry.presentedContentFrame(panelSize: panel.frame.size)

        let finish: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.settle(token) {
                panel.orderOut(nil)
                if panel.alphaValue != 1 { panel.alphaValue = 1 }
                self.phase = .hidden
                ClipboardStore.shared.setBarVisible(false)
                AppController.shared.barDidHide()
            }
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            fade(panel: panel, to: 0, duration: Self.reduceMotionDuration, then: finish)
            return
        }

        let target = presented.offsetBy(dx: 0, dy: -presented.height)
        let distance = target.origin.y - root.surface.frame.origin.y
        let duration = Self.proportionalDuration(Self.hideDuration,
                                                 distance: distance,
                                                 fullDistance: presented.height)
        slide(to: target, duration: duration, timing: Self.hideTiming, then: finish)
    }

    /// True while the bar is sliding away. A show that arrives now turns it
    /// round; the bar was never closed.
    var isHiding: Bool {
        if case .hiding = phase { return true }
        return false
    }

    private var isInTransition: Bool {
        switch phase {
        case .showing, .hiding: return true
        case .hidden, .shown: return false
        }
    }

    /// Stops a slide where it is on screen. A transition that interrupts
    /// another then starts from there, so the bar turns round instead of
    /// jumping to the far end of the one it cut short.
    private func freezeSurface() {
        let surface = root.surface
        guard let layer = surface.layer, layer.animationKeys()?.isEmpty == false,
              let shown = layer.presentation() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        if surface.frame.size == shown.frame.size {
            surface.setFrameOrigin(shown.frame.origin)
        } else {
            surface.frame = shown.frame
        }
        CATransaction.commit()
    }

    /// Moves the surface with Core Animation rather than a per-frame timer on
    /// the main thread, so the slide keeps its frame rate whatever the strip is
    /// doing at the time.
    ///
    /// Both the completion handler and a backstop timer call `finish`. The
    /// timer is what actually guarantees progress - AppKit drops completion
    /// handlers when a later animation replaces them.
    private func slide(to frame: NSRect,
                       duration: TimeInterval,
                       timing: CAMediaTimingFunction,
                       then finish: @escaping @MainActor @Sendable () -> Void) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = timing
            ctx.allowsImplicitAnimation = true
            if root.surface.frame.size == frame.size {
                root.surface.setFrameOrigin(frame.origin)
            } else {
                root.surface.frame = frame
            }
        }, completionHandler: {
            MainActor.assumeIsolated { finish() }
        })
        scheduleSettleBackstop(after: duration + 0.05, finish: finish)
    }

    private func fade(panel: NSWindow,
                      to alpha: CGFloat,
                      duration: TimeInterval,
                      then finish: @escaping @MainActor @Sendable () -> Void) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = Self.reduceMotionTiming
            panel.animator().alphaValue = alpha
        }, completionHandler: {
            MainActor.assumeIsolated { finish() }
        })
        scheduleSettleBackstop(after: duration + 0.05, finish: finish)
    }

    private func scheduleSettleBackstop(after delay: TimeInterval,
                                        finish: @escaping @MainActor @Sendable () -> Void) {
        settleBackstop?.cancel()
        let work = DispatchWorkItem { finish() }
        settleBackstop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Lays the bar out and draws it while it is off screen, on the display it
    /// would open on now. AppKit does neither for an ordered-out window, so
    /// whatever changed while the bar was hidden - a new clip, the reset after
    /// a hide - would otherwise all be worked through inside the next hotkey
    /// press, before the first frame of the slide.
    func layoutHidden() {
        guard phase == .hidden, let panel = window, let screen = Self.targetScreen() else { return }
        let frame = BarResizeGeometry.panelFrame(for: Settings.shared.barHeight, in: screen.visibleFrame)
        let presented = BarResizeGeometry.presentedContentFrame(panelSize: frame.size)
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
        }
        if root.surface.frame != presented {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.surface.frame = presented
            CATransaction.commit()
        }
        root.layoutSubtreeIfNeeded()
        root.displayIfNeeded()
    }

    @objc private func storeDidSave() {
        layoutHidden()
    }

    /// Drops the bar with no animation and no completion handler to depend on.
    /// Used after sleep or a display change, where an in-flight transition can be
    /// left stranded on a screen that no longer exists.
    func forceHide() {
        stopWheelMonitor()
        resizeSession = nil
        _ = beginTransition()
        phase = .hidden
        awaitingScreen = nil
        ClipboardStore.shared.setBarVisible(false)
        root.surface.layer?.removeAllAnimations()
        root.clearHover()
        if let panel = window {
            panel.orderOut(nil)
            if panel.alphaValue != 1 { panel.alphaValue = 1 }
        }
    }

    var searchOwnsFirstResponder: Bool {
        searchBridge.ownsFirstResponder(in: window)
    }

    @discardableResult
    func focusSearchAtEnd() -> Bool {
        searchBridge.focusAtEnd()
    }

    func resignSearch() {
        searchBridge.resign()
    }

    func beginBarResize(at screenPoint: NSPoint) {
        guard phase == .shown,
              resizeSession == nil,
              let panel = window,
              let visibleFrame = targetVisibleFrame else { return }
        resizeSession = BarResizeSession(
            initialPanelHeight: panel.frame.height,
            initialScreenY: screenPoint.y,
            visibleFrame: visibleFrame
        )
    }

    func updateBarResize(at screenPoint: NSPoint) {
        guard phase == .shown, let resizeSession else { return }
        applyResizeFrame(resizeSession.frame(atScreenY: screenPoint.y))
    }

    func endBarResize(at screenPoint: NSPoint) {
        guard phase == .shown, let resizeSession else { return }
        let frame = resizeSession.frame(atScreenY: screenPoint.y)
        let persistedHeight = resizeSession.finalPersistedHeight(atScreenY: screenPoint.y)
        self.resizeSession = nil
        applyResizeFrame(frame)
        Settings.shared.barHeight = persistedHeight
    }

    func cancelBarResize() {
        guard let resizeSession else { return }
        self.resizeSession = nil
        guard phase == .shown else { return }
        applyResizeFrame(resizeSession.cancelledFrame)
    }

    func adjustBarHeight(by delta: CGFloat) {
        guard phase == .shown,
              resizeSession == nil,
              let panel = window,
              let visibleFrame = targetVisibleFrame else { return }
        let requested = Double(panel.frame.height + delta)
        let frame = BarResizeGeometry.panelFrame(for: requested, in: visibleFrame)
        applyResizeFrame(frame)
        Settings.shared.barHeight = Double(frame.height)
    }

    /// `display: false` while a drag is in flight: the live resize session
    /// calls this for every pointer sample, and asking AppKit to flush the
    /// window and its SwiftUI-hosted content synchronously each time is what
    /// made the bar drag behind the pointer. The final frame is drawn by the
    /// next run-loop turn, and a discrete keyboard step still coalesces fine.
    private func applyResizeFrame(_ frame: NSRect) {
        guard let panel = window, frame.width > 0, frame.height > 0 else { return }
        panel.setFrame(frame, display: false)
        root.surface.frame = BarResizeGeometry.presentedContentFrame(
            panelSize: frame.size
        )
        BarClickRouter.shared.markFramesDirty()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        root.invalidateCursor()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard Settings.shared.hideOnClickOutside,
              phase == .shown,
              !AppController.shared.suppressAutoHide else { return }
        AppController.shared.hideBar()
    }
}
