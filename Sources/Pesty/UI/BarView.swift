import SwiftUI

struct BarView: View {
    let searchBridge: BarSearchFieldBridge

    var body: some View {
        ZStack {
            panelBackground
        }
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                BarTopBar(searchBridge: searchBridge)
                BarStripView()
            }
        }
        .overlay(alignment: .top) {
            BarResizeHandleOverlay()
        }
        // Hardware-accelerated continuous squircle clipping instead of a custom
        // Path Shape mask, avoiding a full-panel offscreen render pass on every
        // scroll and animation frame.
        .clipShape(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var panelBackground: some View {
        if #available(macOS 26.0, *) {
            // The glass panel provides the blur; the wash pins its value so a
            // dark bar does not collapse into the desktop behind it.
            Theme.panelWash
        } else {
            VisualEffectView(material: .hudWindow)
            Theme.panelTint
        }
    }
}

/// Isolated so `barHeight` and `showBarResizeHandle` changes never re-evaluate
/// the top bar or the card strip.
private struct BarResizeHandleOverlay: View {
    private var settings: Settings { Settings.shared }

    var body: some View {
        // Paste has no grabber: its whole top edge drags. The edge is
        // always live, and Settings only decides whether the pill shows.
        BarResizeHandle(
            accessibilityValue: CGFloat(settings.barHeight),
            showsGrip: settings.showBarResizeHandle,
            onBegin: AppController.shared.beginBarResize,
            onChange: AppController.shared.updateBarResize,
            onEnd: AppController.shared.endBarResize,
            onCancel: AppController.shared.cancelBarResize,
            onAccessibilityAdjustment: AppController.shared.adjustBarHeight)
    }
}

/// Isolated from the card strip so search expansion, multi-selection count,
/// undo availability, and sync status never trigger a strip diff.
private struct BarTopBar: View {
    let searchBridge: BarSearchFieldBridge
    private var store: ClipboardStore { ClipboardStore.shared }
    private var settings: Settings { Settings.shared }

    private var searchIsActive: Bool {
        store.barInputMode == .search || !store.searchText.isEmpty
    }

    private var searchTextBinding: Binding<String> {
        Binding(
            get: { store.searchText },
            set: { AppController.shared.updateBarSearchText($0) }
        )
    }

    var body: some View {
        // Paste's own row: the search control and the sources travel together
        // as one cluster in the middle of the bar, the transient actions sit to
        // its left, and the overflow menu holds the trailing edge. Equal spacers
        // keep the cluster centered between those edge actions instead of
        // pinning the sources to the leading edge.
        HStack(spacing: 6) {
            Spacer(minLength: 8)

            // The transient actions give the row back to the search control while
            // a query is running: Paste's expanded state is the field plus a
            // minimized source row, and a "Delete 3" pill next to a half-width
            // field reads as two competing toolbars.
            if !searchIsActive {
                if store.multiSelectedIDs.count > 1 {
                    bulkDeleteButton
                }
                if store.hasUndoableDeletion {
                    undoButton
                }
            }

            HStack(spacing: 6) {
                searchField
                    // The window-level click handler needs to know where this
                    // control is, so a click on the panel's dead space can be told
                    // apart from a click that belongs to the field.
                    .background(ChromeFrameReporter(region: .search))
                PinboardTabs(collapsed: searchIsActive)
                    .background(ChromeFrameReporter(region: .tabs))
            }

            Spacer(minLength: 8)

            #if MAS
            if settings.cloudKitSync { syncButton }
            #else
            if settings.iCloudSync { syncButton }
            #endif
            moreMenu
        }
        .padding(.horizontal, 18)
        .frame(height: Theme.topBarHeight)
        .animation(.easeOut(duration: 0.18), value: searchIsActive)
    }

    private var syncButton: some View {
        Button {
            AppController.shared.toggleICloudSync()
        } label: {
            Image(systemName: settings.iCloudSync ? "checkmark.icloud.fill" : "arrow.triangle.2.circlepath")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(settings.iCloudSync ? Theme.selection : Theme.chromeTextSecondary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(settings.iCloudSync ? L("iCloud sync on") : L("Turn on iCloud sync"))
    }

    /// Paste's search affordance: a bare magnifying glass that expands in
    /// place into a field and takes focus.
    ///
    /// The native field stays mounted even while collapsed. The key monitor
    /// focuses it synchronously and returns the very first keystroke to it, so
    /// type-anywhere search never loses a character to the transition; a view
    /// that only existed after the click would swallow that character.
    /// Paste expands this control by swapping Auto Layout constraint sets
    /// (`activeSearchConstraints`), so one container width interpolates between
    /// the glyph and the field. A SwiftUI equivalent that flipped two sibling
    /// views between `width 22` and `width 200` had no intermediate state to
    /// animate - both nodes were simply replaced, and the row snapped.
    ///
    /// So the group is a single container with one interpolating width, and the
    /// children are positioned inside it. The magnifier does not move: Paste
    /// keeps it inside the expanded capsule at the inset it rests at, and the
    /// field grows into the room to its right instead of replacing it.
    private var searchField: some View {
        // Resting, the control is a 28 pt square holding the glyph. Expanded,
        // Paste's field measures ~470 pt including its focus ring.
        let collapsedWidth: CGFloat = 28
        let expandedWidth: CGFloat = 470
        let width = searchIsActive ? expandedWidth : collapsedWidth

        let sideInset: CGFloat = 10
        let glyphWidth: CGFloat = 16
        let glyphGap: CGFloat = 6
        let trailingWidth: CGFloat = 18
        let trailingGap: CGFloat = 6
        // What the field does not get: the glyph's slot on the left, the
        // trailing control's on the right.
        let leadingChrome = sideInset + glyphWidth + glyphGap
        let trailingChrome = trailingGap + trailingWidth + sideInset
        // Collapsed, the field keeps a real width rather than collapsing to
        // zero: it stays mounted so the key monitor can hand it the first
        // keystroke, and the editor AppKit installs for a zero-width field
        // resigns the moment it is attached.
        let fieldWidth = searchIsActive
            ? max(0, width - leadingChrome - trailingChrome)
            : collapsedWidth

        return ZStack(alignment: .leading) {
            Button {
                AppController.shared.beginBarSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.chromeTextSecondary)
                    .frame(width: glyphWidth, height: 26)
                    // The hit target covers the inset too, so the resting
                    // control is a comfortable square rather than the 13 pt
                    // symbol inside it.
                    .padding(.leading, sideInset)
                    .frame(width: leadingChrome, height: 28, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Search"))
            .accessibilityLabel(L("Search"))

            NativeBarSearchField(
                text: searchTextBinding,
                bridge: searchBridge,
                onBegin: { AppController.shared.setBarSearchEditing(true) },
                onEnd: { AppController.shared.setBarSearchEditing(false) },
                onSubmit: { AppController.shared.pasteSelected() },
                onCancel: { AppController.shared.cancelBarSearchOrHide() },
                onMoveSelection: { store.moveSelection(by: $0) }
            )
            // The field occupies whatever the glyph and the trailing control
            // are not using, so its own width is derived from the one animated
            // value instead of being animated separately.
            .frame(width: fieldWidth, height: 22, alignment: .leading)
            .padding(.leading, searchIsActive ? leadingChrome : 0)
            .opacity(searchIsActive ? 1 : 0)
            .allowsHitTesting(searchIsActive)
            .accessibilityHidden(!searchIsActive)

            Button {
                AppController.shared.clearBarSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.chromeTextTertiary)
                    .frame(width: trailingWidth, height: trailingWidth)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Clear search"))
            .accessibilityLabel(L("Clear search"))
            .padding(.trailing, sideInset)
            .frame(width: width, alignment: .trailing)
            .opacity(searchIsActive ? 1 : 0)
            .allowsHitTesting(searchIsActive)
            .accessibilityHidden(!searchIsActive)
        }
        .frame(width: width, height: 28, alignment: .leading)
        // Paste's expanded field is a capsule in the same gray the tab
        // selection uses; collapsed, the control is just the glyph.
        .background(searchIsActive ? Theme.pillBG : Color.clear, in: Capsule())
        // ...outlined while it holds the keyboard, the way a focused field is
        // everywhere else. Kept mounted with animated opacity so the focus ring
        // fades cleanly in lockstep with the expansion instead of popping.
        .overlay {
            Capsule()
                .strokeBorder(Theme.searchFocusRing, lineWidth: 3)
                .opacity(searchIsActive ? 1 : 0)
        }
        // An active query keeps its width over the tab strip's ScrollView,
        // which is infinitely flexible and would otherwise squeeze the field.
        .layoutPriority(searchIsActive ? 2 : 0)
    }

    private var bulkDeleteButton: some View {
        let count = store.multiSelectedIDs.count
        return Button(role: .destructive) {
            AppController.shared.deleteEffectiveSelection()
        } label: {
            Label(L("Delete %ld", count), systemImage: "trash")
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help(L("Delete %ld selected clips (⌘⌫)", count))
        .accessibilityLabel(L("Delete %ld selected clips", count))
    }

    private var undoButton: some View {
        Button {
            store.undoLastDelete()
        } label: {
            Label(L("Undo"), systemImage: "arrow.uturn.backward")
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help(L("Undo the last deletion (⌘Z), available for 5 minutes"))
        .accessibilityLabel(L("Undo last deletion"))
    }

    private var moreMenu: some View {
        Menu {
            Button { AppController.shared.showSettings() } label: {
                Label(L("Settings…"), systemImage: "gearshape")
            }
            Button { store.clearHistory() } label: {
                Label(L("Clear History"), systemImage: "trash")
            }
            Divider()
            Button { AppController.shared.showAbout() } label: {
                Label(L("About Pesty"), systemImage: "info.circle")
            }
            Button { NSApp.terminate(nil) } label: {
                Label(L("Quit Pesty"), systemImage: "power")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.chromeTextSecondary)
                .frame(width: 30, height: 30)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 34)
        .fixedSize()
    }
}

/// The horizontal card strip, isolated from chrome state so search expansion,
/// multi-selection, undo badges, and presentation resets never re-diff cards.
private struct BarStripView: View {
    private var store: ClipboardStore { ClipboardStore.shared }
    private var settings: Settings { Settings.shared }

    /// The strip's scroll view, captured by `StripScrollViewProbe`.
    @State private var stripScrollView: NSScrollView?

    /// Identifies the padded scroll content for fallback scroll-to-start when
    /// the AppKit `NSScrollView` has not resolved yet.
    private static let stripStartID = "stripStart"

    var body: some View {
        GeometryReader { geometry in
            let side = BarView.cardSide(forStripHeight: geometry.size.height)
            // Square cards of `side` need `side + paddings` of strip height.
            // The scroll view used to size itself to the taller of that and
            // the row's measured intrinsic width-driven height; here the
            // height is stated once and never re-measured.
            let rowHeight = side + Theme.stripTopPadding + Theme.stripBottomPadding
            let items = store.visibleItems
            let isHistory = (store.source == .history)
            let activeBoardColorHex: String? = {
                if case .pinboard(let id) = store.source {
                    return store.pinboardColorHex(for: id)
                }
                return nil
            }()

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: Theme.cardSpacing) {
                        // Cards are pure value-driven views; selection and hover
                        // live on per-id flags in `CardBackdrop` and `QuickPasteHint`.
                        ForEach(items, id: \.id) { item in
                            let pos = store.visibleIndex(of: item.id)
                            let quickPasteNumber = pos < 9 ? "\(pos + 1)" : nil
                            let boardHex = activeBoardColorHex ?? item.list.flatMap { store.pinboardColorHex(for: $0) }
                            ClipCardView(item: item,
                                         side: side,
                                         isHistory: isHistory,
                                         boardColorHex: boardHex,
                                         quickPasteNumber: quickPasteNumber)
                                .id(item.id)
                                // Shadow, selection ring and hover outline,
                                // and the rectangle the click router reads at
                                // mouse-down.
                                .background { CardBackdrop(id: item.id) }
                                .transition(.asymmetric(
                                    insertion: .scale(scale: 0.94).combined(with: .opacity),
                                    removal: .opacity))
                        }
                    }
                    .padding(.horizontal, Theme.cardStripHorizontalPadding)
                    .padding(.top, Theme.stripTopPadding)
                    .padding(.bottom, Theme.stripBottomPadding)
                    // Paste hangs its cards from the top bar; without this the
                    // scroll view centers a shorter-than-viewport strip.
                    .frame(height: rowHeight, alignment: .top)
                    // Keyed on an O(1) mutation token that only increments for
                    // in-place edits while the bar is visible (delete, undo,
                    // live capture) — avoiding O(N) UUID array comparisons and
                    // overlapping springs during search typing, tab switches, or
                    // off-screen resets.
                    .animation(.spring(response: 0.26, dampingFraction: 0.86),
                               value: store.stripAnimationToken)
                    .id(Self.stripStartID)
                }
                // The scroll view itself, so the probe can find it and wheel /
                // keyboard scrolling can drive `NSClipView` directly.
                .background(StripScrollViewProbe { scrollView in
                    stripScrollView = scrollView
                    if let scrollView, let root = scrollView.window?.contentView as? BarRootView {
                        root.cachedStripScrollView = scrollView
                    }
                })
                .background {
                    StripScrollController(
                        onResetStart: {
                            scrollToStart(proxy: proxy)
                        },
                        onSelected: { old, new in
                            selectionDidMove(from: old, to: new, cardSide: side, proxy: proxy)
                        },
                        onPositionPolicy: { id in
                            scrollTo(id, cardSide: side, proxy: proxy, animated: true)
                        }
                    )
                }
                .overlay { BarEmptyStateView() }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func scrollToStart(proxy: ScrollViewProxy) {
        if let scrollView = stripScrollView {
            let clip = scrollView.contentView
            let targetOrigin = NSPoint(x: 0, y: clip.bounds.origin.y)
            snapScroll(scrollView, clip: clip, to: targetOrigin)
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(Self.stripStartID, anchor: .leading)
        }
    }

    /// Cancels any in-flight `NSClipView` bounds animation and lands immediately
    /// on `origin`, so held arrow keys and presentation resets never fight a
    /// lingering Core Animation tween.
    private func snapScroll(_ scrollView: NSScrollView, clip: NSClipView, to origin: NSPoint) {
        let hasRunningBoundsAnimation = clip.layer?.animationKeys()?.isEmpty == false
        guard hasRunningBoundsAnimation || clip.bounds.origin != origin else { return }
        if hasRunningBoundsAnimation {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                ctx.allowsImplicitAnimation = false
                clip.animator().setBoundsOrigin(origin)
            }
        }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
        BarClickRouter.shared.markFramesDirty()
    }

    /// Decides whether a selection change moves the strip, and how.
    ///
    /// Both `keepVisible` and centering modes suppress scroll animations during
    /// held arrow-key repeats (`isFastSelectionRun`), preventing queued tween
    /// backlogs that make keyboard navigation drag behind the selection.
    private func selectionDidMove(from old: UUID?, to new: UUID, cardSide: CGFloat, proxy: ScrollViewProxy) {
        _ = old
        scrollTo(new, cardSide: cardSide, proxy: proxy, animated: !store.isFastSelectionRun)
    }

    private func scrollTo(_ id: UUID, cardSide: CGFloat, proxy: ScrollViewProxy, animated: Bool) {
        let shouldAnimate = animated
            && settings.animatesStripScroll
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if let scrollView = stripScrollView,
           scrollView.userInterfaceLayoutDirection == .leftToRight,
           let document = scrollView.documentView,
           document.frame.width > 0 {
            let index = store.visibleIndex(of: id)
            let count = store.visibleItems.count
            if index < count {
                let clip = scrollView.contentView
                let viewportWidth = clip.bounds.width
                let documentWidth = max(
                    document.frame.width,
                    StripScrollGeometry.contentWidth(itemCount: count, cardSide: cardSide)
                )
                guard let targetX = StripScrollGeometry.targetOriginX(
                    forIndex: index,
                    cardSide: cardSide,
                    currentOriginX: clip.bounds.origin.x,
                    viewportWidth: viewportWidth,
                    documentWidth: documentWidth,
                    position: settings.selectedClipPosition
                ) else { return }

                let targetOrigin = NSPoint(x: targetX, y: clip.bounds.origin.y)
                if shouldAnimate {
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = settings.stripScrollDuration
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        clip.animator().setBoundsOrigin(targetOrigin)
                    }, completionHandler: { [weak scrollView, weak clip] in
                        MainActor.assumeIsolated {
                            guard let scrollView, let clip else { return }
                            scrollView.reflectScrolledClipView(clip)
                            BarClickRouter.shared.markFramesDirty()
                        }
                    })
                } else {
                    snapScroll(scrollView, clip: clip, to: targetOrigin)
                }
                return
            }
        }

        // Fallback before `StripScrollViewProbe` resolves or for RTL layouts.
        if !settings.selectedClipPosition.centersOnEverySelection, isOnScreenFallback(id) {
            return
        }
        let anchor: UnitPoint = settings.selectedClipPosition == .rightEdge ? .trailing : .center
        if shouldAnimate {
            withAnimation(.easeOut(duration: settings.stripScrollDuration)) {
                proxy.scrollTo(id, anchor: anchor)
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(id, anchor: anchor)
            }
        }
    }

    private func isOnScreenFallback(_ id: UUID) -> Bool {
        guard let slot = BarClickRouter.shared.slot(for: id),
              let scrollView = stripScrollView,
              let window = scrollView.contentView.window else { return false }
        let clip = scrollView.contentView
        let visible = clip.convert(clip.bounds, to: nil)
        let windowRect = CGRect(x: visible.minX,
                                y: window.frame.height - visible.maxY,
                                width: visible.width,
                                height: visible.height)
        let tolerance: CGFloat = 1
        return slot.globalFrame.minX >= windowRect.minX - tolerance
            && slot.globalFrame.maxX <= windowRect.maxX + tolerance
    }
}

extension BarView {
    /// Paste's cards are square and sized from the room the strip has: the bar
    /// can be dragged taller and the cards grow with it.
    static func cardSide(forStripHeight height: CGFloat) -> CGFloat {
        let available = height - Theme.stripTopPadding - Theme.stripBottomPadding
        guard available.isFinite, available > 0 else { return Theme.cardMinSide }
        return min(Theme.cardMaxSide, max(Theme.cardMinSide, available))
    }
}

/// Pure horizontal scroll-offset calculations for the uniform-width card strip.
/// Computing scroll targets directly in document coordinates avoids hitting
/// AppKit's view-conversion machinery on every arrow key and lets `keepVisible`
/// nudge by a single card instead of re-centering the whole strip.
enum StripScrollGeometry {
    static func contentWidth(
        itemCount: Int,
        cardSide: CGFloat,
        spacing: CGFloat = Theme.cardSpacing,
        horizontalPadding: CGFloat = Theme.cardStripHorizontalPadding
    ) -> CGFloat {
        guard itemCount > 0 else { return 0 }
        return horizontalPadding * 2
            + CGFloat(itemCount) * cardSide
            + CGFloat(itemCount - 1) * spacing
    }

    static func cardRange(
        at index: Int,
        cardSide: CGFloat,
        spacing: CGFloat = Theme.cardSpacing,
        horizontalPadding: CGFloat = Theme.cardStripHorizontalPadding
    ) -> (minX: CGFloat, maxX: CGFloat) {
        let minX = horizontalPadding + CGFloat(index) * (cardSide + spacing)
        return (minX, minX + cardSide)
    }

    /// Returns the target `NSClipView` x-origin to satisfy `position`, or `nil`
    /// when the strip does not need to move.
    static func targetOriginX(
        forIndex index: Int,
        cardSide: CGFloat,
        currentOriginX: CGFloat,
        viewportWidth: CGFloat,
        documentWidth: CGFloat,
        position: SelectedClipPosition,
        spacing: CGFloat = Theme.cardSpacing,
        horizontalPadding: CGFloat = Theme.cardStripHorizontalPadding
    ) -> CGFloat? {
        guard index >= 0, viewportWidth > 0 else { return nil }
        let maxOriginX = max(0, documentWidth - viewportWidth)
        let card = cardRange(at: index, cardSide: cardSide, spacing: spacing, horizontalPadding: horizontalPadding)
        let tolerance: CGFloat = 1

        let ideal: CGFloat
        switch position {
        case .keepVisible:
            if card.minX >= currentOriginX - tolerance
                && card.maxX <= currentOriginX + viewportWidth + tolerance {
                return nil
            }
            if card.minX < currentOriginX {
                ideal = card.minX - horizontalPadding
            } else {
                ideal = card.maxX + horizontalPadding - viewportWidth
            }
        case .center:
            ideal = card.minX + cardSide / 2 - viewportWidth / 2
        case .rightEdge:
            ideal = card.maxX + horizontalPadding - viewportWidth
        }

        let clamped = min(max(0, ideal), maxOriginX)
        return abs(clamped - currentOriginX) > 0.5 ? clamped : nil
    }
}

/// Isolated so empty-state text (which reads `searchText`) never subscribes the
/// strip body to search query changes directly.
private struct BarEmptyStateView: View {
    private var store: ClipboardStore { ClipboardStore.shared }

    var body: some View {
        if store.visibleItems.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: store.searchText.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(Theme.chromeTextTertiary)
                Text(store.searchText.isEmpty
                     ? L("Nothing copied yet")
                     : L("No matches for “%@”", store.searchText))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.chromeTextSecondary)
            }
        }
    }
}

/// Owns `selectedID`, `barPresentationToken`, and `selectedClipPosition` so
/// the strip body does not subscribe to any of them.
private struct StripScrollController: View {
    let onResetStart: () -> Void
    let onSelected: (_ old: UUID?, _ new: UUID) -> Void
    let onPositionPolicy: (UUID) -> Void
    private var store: ClipboardStore { .shared }
    private var settings: Settings { .shared }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: store.barPresentationToken) { _, _ in
                onResetStart()
            }
            .onChange(of: store.selectedID) { old, new in
                guard let new else { return }
                onSelected(old, new)
            }
            .onChange(of: settings.selectedClipPosition) { _, _ in
                guard let id = store.selectedID else { return }
                onPositionPolicy(id)
            }
    }
}

// MARK: - AppKit probes

/// Publishes one control's rectangle to the click router in AppKit window
/// coordinates (top-left origin), matching `BarPanel.windowPoint` and
/// `CardBackdropView.currentFrame` even when the hosted glass card is inset
/// inside a full-width panel window.
struct ChromeFrameReporter: NSViewRepresentable {
    let region: BarClickRouter.Chrome

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.region = region
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.region = region
        view.publishIfNeeded()
    }

    final class ProbeView: NSView {
        var region: BarClickRouter.Chrome = .search
        private var lastPublishedFrame: CGRect = .zero

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            publishIfNeeded()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            publishIfNeeded()
        }

        func publishIfNeeded() {
            guard let window, bounds.width > 0, bounds.height > 0 else { return }
            let inWindow = convert(bounds, to: nil)
            let frame = CGRect(
                x: inWindow.minX,
                y: window.frame.height - inWindow.maxY,
                width: inWindow.width,
                height: inWindow.height
            )
            guard frame != lastPublishedFrame else { return }
            lastPublishedFrame = frame
            BarClickRouter.shared.registerChrome(region, frame: frame)
        }
    }
}

/// The strip's own horizontal scroller.
///
/// `enclosingScrollView` finds nothing because SwiftUI's `ScrollView` does not
/// expose its `NSScrollView` to descendants, so the search walks the window
/// instead. Taking the *first* scroll view found is wrong: the window also
/// hosts narrow vertical scrollers elsewhere (a 140 pt one is the settings
/// list), and any of those answers every question with nonsense. The strip is
/// the one that is both horizontally scrollable and the widest found.
@MainActor
func findStripScrollView(in root: NSView) -> NSScrollView? {
    var best: NSScrollView?
    func visit(_ view: NSView) {
        if let scroll = view as? NSScrollView {
            let width = scroll.contentView.bounds.width
            let height = scroll.contentView.bounds.height
            if width > height, best == nil || width > best!.contentView.bounds.width {
                best = scroll
            }
        }
        for sub in view.subviews { visit(sub) }
    }
    visit(root)
    return best
}

/// Hands the enclosing `NSScrollView` to SwiftUI.
struct StripScrollViewProbe: NSViewRepresentable {
    let onResolve: (NSScrollView?) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onResolve = onResolve
    }

    final class ProbeView: NSView {
        var onResolve: ((NSScrollView?) -> Void)?

        static func findScrollView(from view: NSView) -> NSScrollView? {
            guard let root = view.window?.contentView else { return nil }
            return findStripScrollView(in: root)
        }
        private var resolved = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !resolved, window != nil else { return }
            resolved = true
            // One turn later: at `viewDidMoveToWindow` the scroll view has been
            // attached but has not finished laying out its clip view, so the
            // document view still reports a zero-height frame.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onResolve?(Self.findScrollView(from: self))
            }
        }
    }
}
