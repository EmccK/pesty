import AppKit
import Foundation
import SwiftUI

/// Turns a click into a selection synchronously, at the window level.
///
/// SwiftUI's `onTapGesture(count: 2)` and `onTapGesture` cannot coexist without
/// the single tap waiting out the system double-click interval: as long as a
/// double-tap recognizer is attached to the same view, a single tap stays
/// "undecided" until the second click fails to arrive. `NSEvent.clickCount`
/// already knows the answer — it is 1 on the first click and 2 on the second —
/// so handling the event in `BarPanel.sendEvent` removes the wait entirely
/// instead of trying to out-order the recognizers.
///
/// The router needs to answer three questions and nothing else: which clip was
/// under the pointer, whether a modifier asked for a multi-selection, and
/// whether this is a first or second click.
@MainActor
final class BarClickRouter {
    /// Click traces in Console (`Pesty.click`). Set to `true` while chasing a selection miss.
    static var logsClicks = false

    /// Position of each realized card, in window coordinates with a top-left
    /// origin — the same space `BarPanel` converts the click into.
    struct CardSlot: Equatable {
        let id: UUID
        let globalFrame: CGRect
    }

    static let shared = BarClickRouter()

    /// The bar's own controls, as far as the click handler is concerned.
    ///
    /// Only the two regions a click can land on *while the search field is
    /// open* need naming: the field itself and the source row. Everything else
    /// in the panel is either a card (handled separately) or dead space.
    enum Chrome: String, CaseIterable {
        case search
        case tabs
    }

    private var slots: [CardSlot] = []
    private var slotIndexByID: [UUID: Int] = [:]
    private var chromeFrames: [Chrome: CGRect] = [:]
    private let probes = NSHashTable<CardBackdropView>.weakObjects()
    private var framesDirty = true

    /// Records one control's rectangle in window coordinates, the same space
    /// the card slots use.
    func registerChrome(_ region: Chrome, frame: CGRect) {
        if chromeFrames[region] != frame { chromeFrames[region] = frame }
    }

    /// True when `point` landed on a control the panel must not treat as dead
    /// space. An unregistered region simply is not on screen yet, which reads
    /// as dead space - the safe answer, because the search is only ever
    /// collapsed when it is open, and an open field has registered itself.
    func isOnChrome(_ point: CGPoint) -> Bool {
        chromeFrames.values.contains { $0.contains(point) }
    }

    func markFramesDirty() {
        framesDirty = true
    }

    func track(_ probe: CardBackdropView) {
        if !probes.contains(probe) {
            probes.add(probe)
        }
        framesDirty = true
    }

    /// Drops a card that left the hierarchy. A stale rectangle used to keep
    /// answering clicks, and the click was then thrown away because that id
    /// was no longer on screen.
    func untrack(_ probe: CardBackdropView) {
        let id = probe.clipID
        probe.clipID = nil
        probes.remove(probe)
        framesDirty = true
        guard let id else { return }
        if !probes.allObjects.contains(where: { $0.clipID == id }) {
            if let idx = slotIndexByID.removeValue(forKey: id) {
                slots.remove(at: idx)
                for i in idx..<slots.count {
                    slotIndexByID[slots[i].id] = i
                }
            }
        }
    }

    /// Re-reads every card from AppKit when geometry has changed since the last
    /// sample. Scroll moves the views without invalidating SwiftUI geometry, so
    /// scroll/layout/track events mark `framesDirty`; steady pointer motion over
    /// a stationary strip reuses the cached slots with zero AppKit conversions.
    func refreshFrames(force: Bool = false) {
        guard force || framesDirty else { return }
        framesDirty = false
        slots.removeAll(keepingCapacity: true)
        slotIndexByID.removeAll(keepingCapacity: true)
        for probe in probes.allObjects {
            guard let id = probe.clipID, let frame = probe.currentFrame() else { continue }
            let slot = CardSlot(id: id, globalFrame: frame)
            if let existing = slotIndexByID[id] {
                slots[existing] = slot
            } else {
                slotIndexByID[id] = slots.count
                slots.append(slot)
            }
        }
    }

    /// The recorded geometry for one card, or nil when the lazy stack has not
    /// realized it (nothing to scroll to, and nothing to compare against).
    func slot(for id: UUID) -> CardSlot? {
        refreshFrames()
        guard let idx = slotIndexByID[id], slots.indices.contains(idx) else { return nil }
        return slots[idx]
    }

    func clear() {
        slots.removeAll(keepingCapacity: true)
        slotIndexByID.removeAll(keepingCapacity: true)
        framesDirty = true
    }

    /// The visible clip under `point`, in top-left window coordinates.
    ///
    /// A slot that scrolled away used to stay registered and win `slots.first`,
    /// after which the click was discarded because that id was no longer
    /// visible. Hits are limited to `visibleIDs`, and an overlap is broken by
    /// the card whose center is nearest the pointer.
    func clipID(atWindowPoint point: CGPoint, visibleIDs: Set<UUID>) -> UUID? {
        clipID(atWindowPoint: point, forceRefresh: true) { visibleIDs.contains($0) }
    }

    /// The same lookup against the strip as it stands. The pointer asks this
    /// on every move, so visibility is the store's own index rather than a
    /// set rebuilt per call.
    func clipID(atWindowPoint point: CGPoint, forceRefresh: Bool = false) -> UUID? {
        let store = ClipboardStore.shared
        return clipID(atWindowPoint: point, forceRefresh: forceRefresh) {
            store.visibleIndex(of: $0) != Int.max
        }
    }

    private func clipID(atWindowPoint point: CGPoint,
                        forceRefresh: Bool,
                        isVisible: (UUID) -> Bool) -> UUID? {
        refreshFrames(force: forceRefresh)
        // Fast path for steady pointer motion: if the card already hovered still
        // contains the point and cards do not overlap (the strip lays them out
        // with fixed spacing), confirm in O(1) without scanning all slots.
        if !forceRefresh,
           let hovered = BarHover.shared.clipID,
           let idx = slotIndexByID[hovered],
           slots.indices.contains(idx),
           CardHitTesting.contains(slots[idx].globalFrame, point),
           isVisible(hovered) {
            return hovered
        }
        return CardHitTesting.bestID(at: point, slots: slots, isVisible: isVisible)
    }

    static func log(_ message: String) {
        guard logsClicks else { return }
        NSLog("%@", "Pesty.click \(message)" as NSString)
    }

    func trace(
        point: CGPoint,
        raw: CGPoint,
        clickCount: Int,
        flags: NSEvent.ModifierFlags,
        isVisible: (UUID) -> Bool,
        action: String
    ) {
        guard Self.logsClicks else { return }
        let described = slots.map { slot in
            let inside = CardHitTesting.contains(slot.globalFrame, point)
            let distance = Int(CardHitTesting.distance(slot.globalFrame, point).rounded())
            return "\(slot.id.uuidString) \(Self.rectText(slot.globalFrame)) inside=\(inside) d=\(distance) visible=\(isVisible(slot.id))"
        }.joined(separator: " || ")
        Self.log(
            "point=(\(Self.num(point.x)),\(Self.num(point.y))) raw=(\(Self.num(raw.x)),\(Self.num(raw.y))) count=\(clickCount) flags=\(Self.flagText(flags)) probes=\(probes.allObjects.count) slots=\(slots.count) [\(described)] action=\(action)"
        )
    }

    private static func num(_ value: CGFloat) -> String {
        String(format: "%.1f", value)
    }

    private static func rectText(_ rect: CGRect) -> String {
        "(\(num(rect.minX)),\(num(rect.minY)) \(num(rect.width))x\(num(rect.height)))"
    }

    private static func flagText(_ flags: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.option) { parts.append("opt") }
        if flags.contains(.control) { parts.append("ctrl") }
        return parts.isEmpty ? "-" : parts.joined(separator: "+")
    }
}

/// One flag per clip so a hover change only invalidates the two cards whose
/// hover state actually flipped, instead of every realized card in the strip.
@Observable
@MainActor
final class HoverFlag {
    var isHovered = false
}

/// The clip under the pointer, for the two things on a card that show it: the
/// outline and the quick-paste number.
///
/// One value, worked out by the panel from the pointer and the cards' own
/// rectangles, instead of an `onHover` on every card. A card passing under a
/// resting pointer is not the pointer arriving on it, and treating it as that
/// repainted cards on every frame of a scroll; the panel leaves this alone
/// while the strip moves and looks again once it stops.
@MainActor
final class BarHover {
    static let shared = BarHover()

    private(set) var clipID: UUID?
    private var flags: [UUID: HoverFlag] = [:]

    func flag(for id: UUID) -> HoverFlag {
        if let existing = flags[id] { return existing }
        let flag = HoverFlag()
        flag.isHovered = (clipID == id)
        flags[id] = flag
        return flag
    }

    func removeFlag(for id: UUID) {
        if clipID != id {
            flags.removeValue(forKey: id)
        }
    }

    func set(_ id: UUID?) {
        guard clipID != id else { return }
        if let old = clipID, let oldFlag = flags[old], oldFlag.isHovered {
            oldFlag.isHovered = false
        }
        clipID = id
        if let new = id, let newFlag = flags[new], !newFlag.isHovered {
            newFlag.isHovered = true
        }
    }
}

struct CardHit: Equatable {
    let id: UUID
    let frame: CGRect
}

enum CardHitTesting {
    static func bestID(at point: CGPoint, slots: [CardHit], visibleIDs: Set<UUID>) -> UUID? {
        bestID(at: point, slots: slots) { visibleIDs.contains($0) }
    }

    static func bestID(at point: CGPoint, slots: [CardHit], isVisible: (UUID) -> Bool) -> UUID? {
        bestID(at: point, count: slots.count, idAt: { slots[$0].id }, frameAt: { slots[$0].frame }, isVisible: isVisible)
    }

    static func bestID(at point: CGPoint, slots: [BarClickRouter.CardSlot], isVisible: (UUID) -> Bool) -> UUID? {
        bestID(at: point, count: slots.count, idAt: { slots[$0].id }, frameAt: { slots[$0].globalFrame }, isVisible: isVisible)
    }

    /// Single-pass, zero-allocation hit resolution using squared distance.
    private static func bestID(
        at point: CGPoint,
        count: Int,
        idAt: (Int) -> UUID,
        frameAt: (Int) -> CGRect,
        isVisible: (UUID) -> Bool
    ) -> UUID? {
        var bestID: UUID?
        var bestDistSq: CGFloat = .infinity
        var bestArea: CGFloat = .infinity
        var bestOffset = -1

        for offset in 0..<count {
            let frame = frameAt(offset)
            guard contains(frame, point) else { continue }
            let id = idAt(offset)
            guard isVisible(id) else { continue }
            let distSq = distanceSquared(frame, point)
            let area = frame.width * frame.height
            let better: Bool
            if distSq != bestDistSq {
                better = distSq < bestDistSq
            } else if area != bestArea {
                better = area < bestArea
            } else {
                better = offset > bestOffset
            }
            if better {
                bestID = id
                bestDistSq = distSq
                bestArea = area
                bestOffset = offset
            }
        }
        return bestID
    }

    /// Includes the max edges. `CGRect.contains` does not, so a click on the
    /// card's trailing or bottom edge used to miss.
    static func contains(_ frame: CGRect, _ point: CGPoint) -> Bool {
        frame.width > 1 && frame.height > 1
            && point.x >= frame.minX && point.x <= frame.maxX
            && point.y >= frame.minY && point.y <= frame.maxY
    }

    static func distanceSquared(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
        let dx = frame.midX - point.x
        let dy = frame.midY - point.y
        return dx * dx + dy * dy
    }

    static func distance(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
        distanceSquared(frame, point).squareRoot()
    }
}

/// What sits behind one card: its shadow, the selection ring and the hover
/// outline, and the rectangle the click router reads.
///
/// The three are layers rather than SwiftUI shapes on purpose. A SwiftUI shape
/// that appears, fades or changes size is redrawn on the main thread, and every
/// redraw first waits for the render server to let go of the previous frame.
/// With an arrow key repeating, that wait landed on every frame and the strip
/// ran at half its frame rate. A layer's opacity is a property the render
/// server animates on its own, so selection and hover cost the strip nothing.
///
/// The rectangle is read from AppKit at click time. SwiftUI's `frame(in:)` was
/// sampled when the card appeared and then left behind: after a scroll the
/// cached rectangle no longer covered the card, so the click missed.
final class CardBackdropView: NSView {
    var clipID: UUID?

    private let shadowLayer = CALayer()
    private let ringLayer = CALayer()
    private let outlineLayer = CALayer()
    private var isSelected = false
    private var isHovered = false
    private var lastLaidOutBounds: CGRect = .zero

    /// The outline is a 1.5 pt line centered 1.5 pt outside the card.
    private static let outlineWidth: CGFloat = 1.5
    private static let outlineReach: CGFloat = 2.25
    private static let fadeTiming = CAMediaTimingFunction(name: .easeOut)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // The drop shadow belongs to a plain silhouette, not to the card:
        // the card's own rounded rect when idle, and the ring's outer rect
        // when selected, which is the card grown by the ring's width.
        for layer in [shadowLayer, ringLayer] {
            layer.shadowColor = .black
            layer.shadowOpacity = 0.18
            layer.shadowRadius = 5
            layer.shadowOffset = CGSize(width: 0, height: -2)
        }
        // Paste's selection is a capsule behind the card, not a halo: the
        // card sits inside 4 pt of accent color.
        ringLayer.backgroundColor = NSColor(Theme.selection).cgColor
        ringLayer.cornerCurve = .continuous
        ringLayer.opacity = 0
        outlineLayer.borderColor = NSColor(Theme.selection).withAlphaComponent(0.55).cgColor
        outlineLayer.borderWidth = Self.outlineWidth
        outlineLayer.cornerCurve = .continuous
        outlineLayer.opacity = 0
        for sublayer in [shadowLayer, ringLayer, outlineLayer] {
            layer?.addSublayer(sublayer)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func layout() {
        super.layout()
        BarClickRouter.shared.markFramesDirty()
        guard bounds != lastLaidOutBounds else { return }
        lastLaidOutBounds = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let ring = bounds.insetBy(dx: -Theme.selectedCardRing, dy: -Theme.selectedCardRing)
        let ringRadius = Theme.cardCorner + Theme.selectedCardRing
        shadowLayer.frame = bounds
        shadowLayer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Theme.cardCorner,
                                        cornerHeight: Theme.cardCorner, transform: nil)
        ringLayer.frame = ring
        ringLayer.cornerRadius = ringRadius
        ringLayer.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: ring.size),
                                      cornerWidth: ringRadius, cornerHeight: ringRadius, transform: nil)
        outlineLayer.frame = bounds.insetBy(dx: -Self.outlineReach, dy: -Self.outlineReach)
        outlineLayer.cornerRadius = Theme.cardCorner + Self.outlineWidth / 2
        CATransaction.commit()
    }

    /// Selection has to land on the click, not drift in, so the fades are
    /// short; a card that is created already selected does not fade at all.
    func show(selected: Bool, hovered: Bool, animated: Bool) {
        guard selected != isSelected || hovered != isHovered else { return }
        isSelected = selected
        isHovered = hovered
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.1)
            CATransaction.setAnimationTimingFunction(Self.fadeTiming)
        }
        ringLayer.opacity = selected ? 1 : 0
        shadowLayer.opacity = selected ? 0 : 1
        outlineLayer.opacity = hovered && !selected ? 1 : 0
        CATransaction.commit()
    }

    /// Window coordinates, origin at the top left, matching `BarPanel.windowPoint`.
    func currentFrame() -> CGRect? {
        guard let window, bounds.width > 1, bounds.height > 1 else { return nil }
        let inWindow = convert(bounds, to: nil)
        guard inWindow.width > 1, inWindow.height > 1 else { return nil }
        return CGRect(
            x: inWindow.minX,
            y: window.frame.height - inWindow.maxY,
            width: inWindow.width,
            height: inWindow.height
        )
    }
}

/// The backdrop for one card. Its own view, so that a selection or hover
/// change re-evaluates these few lines and nothing on the card itself.
struct CardBackdrop: View {
    let id: UUID

    var body: some View {
        CardBackdropHost(id: id,
                         selected: ClipboardStore.shared.selectionFlag(for: id).isSelected,
                         hovered: BarHover.shared.flag(for: id).isHovered)
    }
}

private struct CardBackdropHost: NSViewRepresentable {
    let id: UUID
    let selected: Bool
    let hovered: Bool

    func makeNSView(context: Context) -> CardBackdropView {
        let view = CardBackdropView()
        view.clipID = id
        view.show(selected: selected, hovered: hovered, animated: false)
        BarClickRouter.shared.track(view)
        return view
    }

    func updateNSView(_ view: CardBackdropView, context: Context) {
        let sameCard = view.clipID == id
        if !sameCard {
            view.clipID = id
            BarClickRouter.shared.markFramesDirty()
        }
        view.show(selected: selected, hovered: hovered, animated: sameCard)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CardBackdropView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width > 1, height > 1 else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleNSView(_ view: CardBackdropView, coordinator: ()) {
        let oldID = view.clipID
        BarClickRouter.shared.untrack(view)
        if let oldID { BarHover.shared.removeFlag(for: oldID) }
    }
}
