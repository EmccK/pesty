import AppKit
import CryptoKit
import Observation
import os

extension Notification.Name {
    static let pestyStoreDidSave = Notification.Name("PestyStoreDidSave")
}

enum BarSource: Equatable {
    case history
    case pinboard(UUID)
}

/// Whether keyboard focus currently belongs to the native search field or
/// to the clip strip. Lets the key monitor and the search field agree on
/// who owns a given keystroke without probing AppKit's first-responder
/// chain from every call site.
enum BarInputMode: Equatable {
    case cards
    case search
}

/// One object per clip so a selection change notifies the two cards whose
/// flag flipped. A shared `selectedID` would invalidate every card that read it.
@Observable
final class SelectionFlag {
    var isSelected = false
}

@Observable
@MainActor
final class ClipboardStore {
    static let shared = ClipboardStore()

    /// Every clip the app knows about, in one table.
    ///
    /// Paste keeps a single record per copied thing and points it at the
    /// clipboard list or at a pinboard, instead of copying the content into a
    /// second container. Pinning therefore repoints a field; it never duplicates
    /// the clip or its image file, and "is this pinned?" is a property of the
    /// clip rather than a lookup across boards.
    ///
    /// Ordered newest-copied first, which is the history order. A pinboard's
    /// order comes from `pinnedAt`, so one array serves both views.
    private(set) var items: [ClipItem] = [] {
        didSet {
            invalidateVisibleItems()
            indexIsStale = true
        }
    }

    /// Boards carry no clips of their own any more: membership lives on the
    /// clip as `ClipItem.list`.
    private(set) var pinboards: [Pinboard] = [] {
        didSet {
            rebuildPinboardColorIndex()
            invalidateVisibleItems()
        }
    }

    private var undoStack = ClipUndoStack()
    /// True while a deletion can still be undone; drives the bar's Undo button.
    private(set) var hasUndoableDeletion = false
    private var undoExpirationWorkItem: DispatchWorkItem?

    var source: BarSource = .history {
        didSet {
            if source != oldValue { clearMultiSelection(); invalidateVisibleItems() }
        }
    }
    var barInputMode: BarInputMode = .cards
    var searchText: String = "" {
        didSet {
            if searchText != oldValue { clearMultiSelection(); invalidateVisibleItems() }
        }
    }
    var selectedID: UUID? {
        didSet { if selectedID != oldValue { refreshSelectionFlags() } }
    }
    private(set) var multiSelectedIDs: Set<UUID> = [] {
        didSet { if multiSelectedIDs != oldValue { refreshSelectionFlags() } }
    }
    private var selectionAnchorID: UUID?

    /// Set while the user is arrowing through the strip. Keyboard moves arrive
    /// faster than a 0.2 s scroll tween can finish, so the strip jumps instead
    /// of queueing overlapping animations while this is true; a click or a
    /// presentation reset clears it and gets the smooth scroll back.
    private(set) var isFastSelectionRun = false
    private var fastSelectionReset: DispatchWorkItem?

    /// Bumped every time the bar is about to present. The hosting view is
    /// built once and cached, so the strip keeps its scroll offset across
    /// hide/show; selection alone cannot reset it because the newest clip is
    /// usually already selected and `onChange` never fires for equal values.
    private(set) var barPresentationToken = 0

    /// When the bar was last prepared for showing. A card's age is worded
    /// relative to this, so opening the bar brings every age up to date by
    /// changing one value instead of rewriting the clips.
    private(set) var presentationDate = Date()

    /// Incremented only on in-place strip edits while the bar is on screen
    /// (deletes, undo, live captures, pin toggles), giving the strip an O(1)
    /// animation key instead of diffing `[UUID]` across search/tab/hidden updates.
    private(set) var stripAnimationToken = 0
    @ObservationIgnored private(set) var isBarVisible = false

    func setBarVisible(_ visible: Bool) {
        isBarVisible = visible
    }

    private func bumpStripAnimationIfVisible() {
        if isBarVisible { stripAnimationToken &+= 1 }
    }

    private var storeURL: URL
    private var imagesDir: URL
    private var blobsDir: URL
    private var baseDir: URL
    private var saveWorkItem: DispatchWorkItem?

    private var fileWatch: DispatchSourceFileSystemObject?
    /// SHA-256 digest of the last snapshot this process wrote, so the file watch
    /// can tell this app's own save from another Mac's without retaining a full
    /// duplicate copy of `store.json` in memory.
    private nonisolated static let lastWrittenDigest = OSAllocatedUnfairLock<SHA256.Digest?>(initialState: nil)

    /// Clip and board ids deleted here, with when. Another Mac merging this
    /// file drops them instead of syncing them back.
    private var tombstones: [String: Date] = [:]
    private static let tombstoneRetention: TimeInterval = 30 * 86_400

    /// Set when the store file exists but could not be read. Saving would
    /// overwrite history this launch never saw, so it stays off.
    private var storeIsReadOnly = false
    /// Shown once at launch when the history file was unreadable.
    private(set) var launchNotice: String?

    static var localBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pesty", isDirectory: true)
    }

    static var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    static var iCloudBase: URL? {
        guard !isSandboxed else { return nil }
        let p = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: p.path) else { return nil }
        return p.appendingPathComponent("Pesty", isDirectory: true)
    }

    var iCloudAvailable: Bool { ClipboardStore.iCloudBase != nil }

    /// The on-disk store root (history JSON plus saved images), exposed so
    /// Settings can report how much space history actually uses.
    var dataDirectory: URL { baseDir }

    private init() {
        let base = (Settings.shared.iCloudSync ? ClipboardStore.iCloudBase : nil) ?? ClipboardStore.localBase
        baseDir = base
        imagesDir = base.appendingPathComponent("images", isDirectory: true)
        blobsDir = base.appendingPathComponent("blobs", isDirectory: true)
        storeURL = base.appendingPathComponent("store.json")
        prepareDirectories()
        load()
        if Settings.shared.iCloudSync { startWatching() }
    }

    /// Isolated store rooted at a caller-chosen directory, for unit tests.
    init(directory: URL) {
        baseDir = directory
        imagesDir = directory.appendingPathComponent("images", isDirectory: true)
        blobsDir = directory.appendingPathComponent("blobs", isDirectory: true)
        storeURL = directory.appendingPathComponent("store.json")
        prepareDirectories()
        load()
    }

    private func prepareDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: imagesDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.createDirectory(at: blobsDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDir.path)
    }

    // MARK: - Collections

    /// Boards and clips share one table: history is `items`, and `list` names
    /// the board a clip is also on, so "the history" and "the clips on a board"
    /// are the same array read two ways.

    func pinboard(of item: ClipItem) -> Pinboard? {
        guard let list = item.list else { return nil }
        return pinboards.first(where: { $0.id == list })
    }

    /// O(1) board color lookup for cards, kept in sync with `pinboards`.
    /// Reading `pinboards.count` registers observation so recoloring a board
    /// still updates the strip without scanning the array per card.
    func pinboardColorHex(for id: UUID) -> String? {
        _ = pinboards.count
        return cachedPinboardColors[id]
    }

    private func rebuildPinboardColorIndex() {
        var map = [UUID: String](minimumCapacity: pinboards.count)
        for board in pinboards { map[board.id] = board.colorHex }
        cachedPinboardColors = map
    }

    /// Cached result of the `source` + `searchText` projection over the store's
    /// clips.
    ///
    /// The strip asks for this repeatedly in a single layout pass — the list
    /// itself, the animation key, the empty state — and every card used to ask
    /// for its own position, which walked the whole array again. The projection
    /// is now paid once per change to its inputs instead of once per reader.
    ///
    /// Invalidation is by writer, not by caller: `items`, `pinboards`, `source`
    /// and `searchText` each clear it in their own `didSet`, so no mutation site
    /// has to remember to. `didSet` fires for in-place array mutation too
    /// (`insert`, `remove`, `removeAll`), which is how the store edits clips.
    private var cachedVisibleItems: [ClipItem]?
    /// Position of each clip in `cachedVisibleItems`, so a card's ⌘-number
    /// hint costs a dictionary lookup instead of a linear scan.
    ///
    /// `@ObservationIgnored` on every cache below: all of them are written
    /// while cards are on screen, so a card that subscribed to one would
    /// invalidate on each write. Readers depend on `cachedVisibleItems`, the
    /// one cache whose invalidation means "the strip changed".
    @ObservationIgnored private var cachedVisibleIndex: [UUID: Int] = [:]
    @ObservationIgnored private var cachedVisibleIDs: [UUID] = []
    @ObservationIgnored private var cachedPinboardColors: [UUID: String] = [:]
    @ObservationIgnored private var indexByID: [UUID: Int] = [:]
    @ObservationIgnored private var indexByContent: [UInt64: Int] = [:]
    @ObservationIgnored private var indexIsStale = true
    /// One flag per clip, so a selection change repaints the two cards whose
    /// flag flipped. The dictionary itself must stay unobserved: as observed
    /// state, assigning it invalidated every card in the strip - which is what
    /// the per-clip flag exists to avoid.
    @ObservationIgnored private var selectionFlags: [UUID: SelectionFlag] = [:]
    /// The small set of clip IDs whose `SelectionFlag.isSelected` is currently
    /// `true`, making single-selection arrow navigation O(1) instead of walking
    /// every entry in `selectionFlags`.
    @ObservationIgnored private var activeSelectedIDs: Set<UUID> = []
    private let saveQueue = DispatchQueue(label: "pesty.save", qos: .utility)

    private func invalidateVisibleItems() {
        cachedVisibleItems = nil
        cachedVisibleIndex = [:]
    }

    /// The clips the bar is currently showing: the selected pinboard or the
    /// history, narrowed by the search field.
    var visibleItems: [ClipItem] {
        if let cachedVisibleItems { return cachedVisibleItems }
        let base: [ClipItem]
        switch source {
        case .history:
            base = items.filter(\.inHistory)
        case .pinboard(let id):
            base = items
                .filter { $0.list == id }
                .sorted { ($0.pinnedAt ?? $0.createdAt) > ($1.pinnedAt ?? $1.createdAt) }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Both haystack and query are already lowercased; literal matching skips
        // Unicode canonical-equivalence normalization on every keystroke.
        let result = q.isEmpty ? base : base.filter { $0.searchTextLowercased.range(of: q, options: .literal) != nil }
        cachedVisibleItems = result
        var index = [UUID: Int](minimumCapacity: result.count)
        var ids: [UUID] = []
        ids.reserveCapacity(result.count)
        for (position, clip) in result.enumerated() {
            index[clip.id] = position
            ids.append(clip.id)
        }
        cachedVisibleIndex = index
        cachedVisibleIDs = ids
        return result
    }

    var visibleIDs: [UUID] {
        if cachedVisibleItems == nil { _ = visibleItems }
        return cachedVisibleIDs
    }

    /// O(1) lookup for a clip currently in `visibleItems`.
    func visibleItem(withID id: UUID) -> ClipItem? {
        let items = visibleItems
        guard let idx = cachedVisibleIndex[id], items.indices.contains(idx) else { return nil }
        return items[idx]
    }

    var selectedItem: ClipItem? {
        guard let id = selectedID else { return nil }
        return visibleItem(withID: id)
    }

    // MARK: - Capture

    func addCaptured(_ item: ClipItem) {
        var incoming = item
        if let bundleID = incoming.sourceBundleID {
            AppIconProvider.warmCache(for: [bundleID])
        }
        // A fresh capture is a new history entry, so it carries no pin. Copying
        // something that is already on a board does not unpin it - the record
        // that gets bumped to the front keeps its `list` and re-enters history.
        incoming.list = nil
        incoming.pinnedAt = nil
        incoming.inHistory = true
        if let idx = duplicateIndex(of: incoming) {
            releaseFiles(of: [incoming])
            var existing = items.remove(at: idx)
            existing.createdAt = incoming.createdAt
            existing.inHistory = true
            existing.refreshDerivedState()
            items.insert(existing, at: 0)
            bumpStripAnimationIfVisible()
            if source == .history && searchText.isEmpty && multiSelectedIDs.isEmpty {
                selectedID = existing.id
                selectionAnchorID = existing.id
            }
            scheduleSave()
            return
        }
        items.insert(incoming, at: 0)
        spill(&items[0])
        trimHistory()
        bumpStripAnimationIfVisible()
        if source == .history && searchText.isEmpty && multiSelectedIDs.isEmpty {
            selectedID = incoming.id
            selectionAnchorID = incoming.id
        }
        scheduleSave()
    }

    /// A Copy from the Paste Bar is an intentional use of an existing clip.
    /// Promote it explicitly because the clipboard monitor correctly ignores
    /// Pesty's own pasteboard writes, so a plain re-copy would otherwise leave
    /// the clip sitting wherever it already was in history.
    ///
    /// There is one record per clip, so promoting only re-stamps its copy time
    /// and moves it to the front of history. A pinned clip keeps its board.
    func promoteCopiedItem(_ item: ClipItem, at date: Date = .now) {
        guard let idx = itemIndex(of: item.id) else {
            var copy = item
            copy.createdAt = date
            addCaptured(copy)
            return
        }
        var promoted = items.remove(at: idx)
        promoted.createdAt = date
        promoted.inHistory = true
        promoted.refreshDerivedState()
        items.insert(promoted, at: 0)
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    // MARK: - Retention

    func applyRetentionPolicy() {
        let before = items.count
        trimHistory()
        if items.count != before { scheduleSave() }
    }

    func retentionRemovalCount(mode: HistoryRetentionMode, limit: Int, days: Int) -> Int {
        let pruneable = items.filter { $0.inHistory && !$0.isPinned }
        switch mode {
        case .itemCount:
            return max(0, pruneable.count - max(20, limit))
        case .timeInterval:
            // days == 0 means "forever" - no age-based cutoff, just the safety cap.
            guard let cutoff = Self.retentionCutoff(daysAgo: days) else {
                return max(0, pruneable.count - Self.timeRetentionSafetyCap)
            }
            let byAge = pruneable.filter { $0.createdAt < cutoff }.count
            return byAge + max(0, (pruneable.count - byAge) - Self.timeRetentionSafetyCap)
        }
    }

    private static let timeRetentionSafetyCap = 5000

    private static func retentionCutoff(daysAgo days: Int) -> Date? {
        guard days > 0 else { return nil }
        return Date().addingTimeInterval(-TimeInterval(days) * 86_400)
    }

    private(set) var retentionPrunedRecordNames: Set<String> = []

    func isRetentionPruned(_ recordName: String) -> Bool {
        retentionPrunedRecordNames.contains(recordName)
    }

    /// Trims history, skipping pinned clips.
    ///
    /// A pinned clip is still a history entry, so the limit counts only the
    /// clips that are not on a board - otherwise filling a pinboard would
    /// silently push real history out. This matches Paste's own promise on its
    /// history-limit alert: "Pinned items and Pinboards won't be deleted."
    private func trimHistory() {
        var removed: [ClipItem] = []
        let pruneable = items.indices.filter { items[$0].inHistory && !items[$0].isPinned }
        let historyLimit = Settings.shared.historyLimit
        switch Settings.shared.historyRetentionMode {
        case .itemCount:
            if pruneable.count > historyLimit {
                removed = pruneable.dropFirst(historyLimit).map { items[$0] }
            }
        case .timeInterval:
            // days == 0 means "forever" - skip the age cutoff, keep the safety cap.
            if let cutoff = Self.retentionCutoff(daysAgo: Settings.shared.historyRetentionDays) {
                removed += pruneable.map { items[$0] }.filter { $0.createdAt < cutoff }
            }
            let survivors = pruneable.count - removed.count
            if survivors > Self.timeRetentionSafetyCap {
                let keep = Set(pruneable.map { items[$0].id }
                    .prefix(Self.timeRetentionSafetyCap))
                removed += pruneable.map { items[$0] }.filter { !keep.contains($0.id) }
            }
        }
        guard !removed.isEmpty else { return }
        let ids = Set(removed.map(\.id))
        items.removeAll { ids.contains($0.id) }
        releaseFiles(of: removed)
        // Deliberately no tombstone: retention prunes this Mac's history, and
        // a second Mac's copy of the same clip is not this Mac's to delete.
        markRetentionPruned(removed)
        if let sel = selectedID, ids.contains(sel) { selectFirst() }
        reconcileMultiSelection()
    }

    private func markRetentionPruned(_ items: [ClipItem]) {
        let names = items.map { $0.id.uuidString }
        retentionPrunedRecordNames.formUnion(names)
        #if MAS
        CloudSyncService.shared.retainRemoteRecords(named: names)
        #endif
    }

    // MARK: - Deletion

    /// Removes the clip from the active collection (`source`), matching Paste's
    /// context-scoped deletion:
    ///
    /// - From Clipboard History: clears `inHistory`. If the clip is not pinned
    ///   (`list == nil`), the underlying record is deleted; if it is pinned, the
    ///   record stays intact on its pinboard.
    /// - From a Pinboard: clears `list` / `pinnedAt`. If the clip is no longer in
    ///   Clipboard History (`!inHistory`), the underlying record is deleted;
    ///   otherwise it stays in Clipboard History.
    func delete(_ item: ClipItem, permanently: Bool = false) {
        delete(items: [item], from: source, permanently: permanently)
    }

    /// A deletion stays undoable for five minutes unless `permanently` is
    /// set for this one (Option was held) or the setting says so for all.
    func delete(items targets: [ClipItem], from container: BarSource? = nil, permanently: Bool = false) {
        let container = container ?? source
        let ids = Set(targets.map(\.id))
        guard !ids.isEmpty else { return }
        // Captured before removal so repeated deletes walk down the list
        // instead of snapping back to the newest clip every time.
        let deletedIndex = visibleItems.firstIndex(where: { ids.contains($0.id) })
        let selectionDeleted = selectedID.map { ids.contains($0) } ?? false

        let placements = Self.placements(of: ids, in: items, container: container)
        guard !placements.isEmpty else { return }

        var nextItems: [ClipItem] = []
        nextItems.reserveCapacity(items.count)
        var removed: [ClipItem] = []
        for var item in items {
            guard ids.contains(item.id) else {
                nextItems.append(item)
                continue
            }
            switch container {
            case .history:
                item.inHistory = false
            case .pinboard(let boardID):
                if item.list == boardID {
                    item.list = nil
                    item.pinnedAt = nil
                }
            }
            if !item.inHistory && item.list == nil {
                removed.append(item)
            } else {
                nextItems.append(item)
            }
        }
        items = nextItems

        let removedIDs = removed.map(\.id)
        if !removedIDs.isEmpty {
            recordTombstones(removedIDs)
        }
        // Only files for records that actually left `items` can be released,
        // and only when the undo stack is not holding them for a restore.
        if permanently || Settings.shared.deletePermanently {
            releaseFiles(of: removed)
        }
        // Permanent deletes are not undoable.
        if !permanently && !Settings.shared.deletePermanently {
            undoStack.push(placements, at: Date())
            refreshUndoState()
        }

        multiSelectedIDs.subtract(ids)
        if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
        if selectionDeleted {
            let remaining = visibleItems
            if let index = deletedIndex, !remaining.isEmpty {
                selectedID = remaining[min(index, remaining.count - 1)].id
            } else {
                selectFirst()
            }
            selectionAnchorID = selectedID
        }
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    /// Erases Clipboard History, sparing anything pinned.
    ///
    /// Matches Paste's erase-history behaviour: every item leaves Clipboard
    /// History (`inHistory = false`), unpinned records are deleted, and pinned
    /// items stay intact on their pinboards without remaining in history.
    func clearHistory() {
        var nextItems: [ClipItem] = []
        nextItems.reserveCapacity(items.count)
        var removed: [ClipItem] = []
        for var item in items {
            if item.inHistory {
                item.inHistory = false
            }
            if !item.inHistory && item.list == nil {
                removed.append(item)
            } else {
                nextItems.append(item)
            }
        }
        items = nextItems
        if source == .history {
            selectedID = nil
            selectionAnchorID = nil
        } else if selectedItem == nil {
            selectFirst()
        }
        forgetDeletions()
        let removedIDs = removed.map(\.id)
        if !removedIDs.isEmpty {
            recordTombstones(removedIDs)
        }
        releaseFiles(of: removed)
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    private static func placements(of ids: Set<UUID>, in items: [ClipItem],
                                   container: BarSource) -> [ClipPlacement] {
        items.indices.compactMap { index in
            let clip = items[index]
            guard ids.contains(clip.id) else { return nil }
            switch container {
            case .history:
                guard clip.inHistory else { return nil }
            case .pinboard(let boardID):
                guard clip.list == boardID else { return nil }
            }
            return ClipPlacement(container: container,
                                 index: index,
                                 item: clip,
                                 predecessorID: index > 0 ? items[index - 1].id : nil,
                                 successorID: index + 1 < items.count ? items[index + 1].id : nil)
        }
    }

    // MARK: - Undo

    /// Puts the newest deletion back where it was, every clip of a bulk
    /// delete at once, while its five-minute window is open.
    @discardableResult
    func undoLastDelete() -> Bool {
        refreshUndoState()
        guard let deletion = undoStack.pop(at: Date()) else { return false }
        var restored: [UUID] = []
        for placement in deletion.placements.sorted(by: { $0.index < $1.index }) {
            if restore(placement) { restored.append(placement.item.id) }
        }
        refreshUndoState()
        // The clip is back, so the tombstone that recorded its deletion has to
        // go: otherwise the next merge reads it as deleted and removes it again
        // on every Mac that has not seen the undo.
        for id in restored { tombstones.removeValue(forKey: id.uuidString) }
        if let id = restored.first(where: { id in visibleItems.contains(where: { $0.id == id }) }) {
            selectedID = id
            selectionAnchorID = id
        }
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
        return true
    }

    /// A clip that came back by other means in the meantime (copied again,
    /// or synced in) is updated in place rather than doubled.
    private func restore(_ placement: ClipPlacement) -> Bool {
        var item = placement.item
        switch placement.container {
        case .history:
            // If the clip survived on a pinboard after being removed from
            // history, simply re-add its history membership without disturbing
            // its current board.
            if let idx = itemIndex(of: item.id) {
                guard !items[idx].inHistory else { return false }
                items[idx].inHistory = true
                return true
            }
            if let dupIdx = duplicateIndex(of: item) {
                let changed = !items[dupIdx].inHistory
                items[dupIdx].inHistory = true
                releaseFiles(of: [item])
                return changed
            }
            item.inHistory = true
            if let boardID = item.list, !pinboards.contains(where: { $0.id == boardID }) {
                item.list = nil
                item.pinnedAt = nil
            }
            items.insert(item, at: Self.historyInsertionIndex(for: item, in: items))
            return true

        case .pinboard(let boardID):
            guard pinboards.contains(where: { $0.id == boardID }) else {
                releaseFiles(of: [item])
                return false
            }
            // If the clip stayed in history after being removed from the board,
            // restore its pin pointer in place.
            if let idx = itemIndex(of: item.id) {
                guard items[idx].list != boardID else { return false }
                items[idx].list = boardID
                items[idx].pinnedAt = item.pinnedAt ?? Date()
                return true
            }
            if let dupIdx = duplicateIndex(of: item) {
                let changed = items[dupIdx].list != boardID
                items[dupIdx].list = boardID
                items[dupIdx].pinnedAt = item.pinnedAt ?? Date()
                releaseFiles(of: [item])
                return changed
            }
            item.list = boardID
            items.insert(item, at: Self.historyInsertionIndex(for: item, in: items))
            return true
        }
    }

    /// Newest-copied first, which is the order history is read in.
    private static func historyInsertionIndex(for item: ClipItem, in items: [ClipItem]) -> Int {
        items.firstIndex(where: { $0.createdAt < item.createdAt }) ?? items.endIndex
    }

    /// Drops deletions whose window has closed, releasing the image files
    /// they kept, and arms a timer for the next one so the Undo button
    /// retires on time.
    private func refreshUndoState() {
        let now = Date()
        for deletion in undoStack.removeExpired(at: now) {
            releaseFiles(of: deletion.placements.map(\.item))
        }
        hasUndoableDeletion = !undoStack.isEmpty
        undoExpirationWorkItem?.cancel()
        undoExpirationWorkItem = nil
        guard let expiration = undoStack.nextExpiration else { return }
        let work = DispatchWorkItem { [weak self] in self?.refreshUndoState() }
        undoExpirationWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, expiration.timeIntervalSince(now)),
                                      execute: work)
    }

    /// Clear History and removing a Pinboard are the moments deleted content
    /// is expected to be gone for good, so nothing stays restorable. Quitting
    /// forgets as well, since the stack does not outlive the process and the
    /// image files it kept would otherwise be orphaned.
    func forgetDeletions() {
        for deletion in undoStack.removeAll() {
            releaseFiles(of: deletion.placements.map(\.item))
        }
        refreshUndoState()
    }

    // MARK: - Pinboards

    @discardableResult
    func addPinboard(name: String, colorHex: String = Pinboard.randomColorHex) -> Pinboard {
        let b = Pinboard(name: name, colorHex: colorHex)
        pinboards.append(b)
        scheduleSave()
        return b
    }

    func renamePinboard(_ id: UUID, to name: String) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        pinboards[i].name = name
        scheduleSave()
    }

    /// Recolors a board. Every card in it reads the color off the board, so the
    /// strip only has to re-render - nothing about the clips changes.
    func setPinboardColor(_ hex: String, for id: UUID) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        guard pinboards[i].colorHex != hex else { return }
        pinboards[i].colorHex = hex
        scheduleSave()
    }

    /// Removes the board. Clips that are still in Clipboard History stay in
    /// history; pinboard-only clips (previously removed from history) are
    /// removed so no orphaned records are left invisible, matching Paste.
    func deletePinboard(_ id: UUID) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        if case .pinboard(let cur) = source, cur == id { source = .history }
        pinboards.remove(at: i)
        var nextItems: [ClipItem] = []
        nextItems.reserveCapacity(items.count)
        var removed: [ClipItem] = []
        for var item in items {
            if item.list == id {
                item.list = nil
                item.pinnedAt = nil
            }
            if !item.inHistory && item.list == nil {
                removed.append(item)
            } else {
                nextItems.append(item)
            }
        }
        items = nextItems
        recordTombstones([id] + removed.map(\.id))
        releaseFiles(of: removed)
        if selectedItem == nil { selectFirst() }
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    /// Pins the clip to a board by repointing it. No copy is made: the clip
    /// keeps its id, its image file and its place in history, so pinning and
    /// unpinning are reversible without leaving duplicates behind.
    ///
    /// Pinning to a second board moves the clip, because a clip is on one board
    /// at a time - the same cardinality Paste's `ItemEntity.list` has.
    func saveToPinboard(_ item: ClipItem, boardID: UUID) {
        guard pinboards.contains(where: { $0.id == boardID }) else { return }
        guard let index = itemIndex(of: item.id) else { return }
        guard items[index].list != boardID else { return }
        items[index].list = boardID
        items[index].pinnedAt = Date()
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    /// Takes the clip off its board. It stays in history if it is still there;
    /// a pinboard-only clip is removed through the undoable pinboard delete
    /// path so it does not linger as an unreachable orphan.
    func removeFromPinboard(_ item: ClipItem) {
        guard let index = itemIndex(of: item.id), let boardID = items[index].list else { return }
        if !items[index].inHistory {
            delete(items: [items[index]], from: .pinboard(boardID))
            return
        }
        items[index].list = nil
        items[index].pinnedAt = nil
        if selectedItem == nil { selectFirst() }
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    func item(withID id: UUID) -> ClipItem? {
        guard let index = itemIndex(of: id) else { return nil }
        return items[index]
    }

    private func itemIndex(of id: UUID) -> Int? {
        reindexIfNeeded()
        return indexByID[id]
    }

    /// Hash hit confirms with `sameContent`. A miss is new content: no scan.
    /// ponytail: a 64-bit FNV collision scans. Irrelevant at clipboard scale.
    private func duplicateIndex(of item: ClipItem) -> Int? {
        reindexIfNeeded()
        guard let idx = indexByContent[item.contentHash] else { return nil }
        if items.indices.contains(idx), items[idx].sameContent(as: item) { return idx }
        return items.firstIndex { $0.sameContent(as: item) }
    }

    private func reindexIfNeeded() {
        guard indexIsStale else { return }
        indexIsStale = false
        var byID = [UUID: Int](minimumCapacity: items.count)
        var byContent = [UInt64: Int](minimumCapacity: items.count)
        for (offset, item) in items.enumerated() {
            byID[item.id] = offset
            byContent[item.contentHash] = offset
        }
        indexByID = byID
        indexByContent = byContent
        if selectionFlags.count > items.count + 128 {
            let live = Set(items.map(\.id))
            selectionFlags = selectionFlags.filter { live.contains($0.key) }
        }
    }

    // MARK: - Content edits

    @discardableResult
    func updateTextContent(_ text: String, richTextData: Data? = nil, for item: ClipItem) -> Bool {
        guard [.text, .richText, .link].contains(item.type),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let type: ClipType = richTextData != nil ? .richText : (ClipType.isWebLink(text) ? .link : .text)
        let newRTF = richTextData.flatMap { storeBlob($0, ext: "rtf") }
        let previousRTF = item.rtfFileName
        let previousHTML = item.htmlFileName
        let previousText = item.textFileName
        if richTextData == nil, item.htmlFileName == nil, item.type == type, fullText(for: item) == text {
            return false
        }
        let ok = updateContent(of: item) { existing in
            var updated = existing
            updated.type = type
            updated.text = text
            updated.textFileName = nil
            updated.rtfFileName = newRTF
            updated.htmlFileName = nil
            updated.colorHex = nil
            return updated
        }
        if ok {
            spill(&items[0])
            deleteBlobsIfUnused([previousText, previousRTF, previousHTML])
        } else if newRTF != previousRTF {
            deleteBlobsIfUnused([newRTF])
        }
        return ok
    }

    @discardableResult
    func updateColorContent(_ hex: String, for item: ClipItem) -> Bool {
        guard item.type == .color, let color = NSColor(hex: hex) else { return false }
        let normalized = color.hexString
        let previousRTF = item.rtfFileName
        let previousHTML = item.htmlFileName
        let previousText = item.textFileName
        let ok = updateContent(of: item) { existing in
            var updated = existing
            updated.type = .color
            updated.text = nil
            updated.textFileName = nil
            updated.rtfFileName = nil
            updated.htmlFileName = nil
            updated.colorHex = normalized
            return updated
        }
        if ok {
            deleteBlobsIfUnused([previousRTF, previousHTML, previousText])
        }
        return ok
    }

    private func updateContent(of item: ClipItem, transform: (ClipItem) -> ClipItem) -> Bool {
        guard let i = itemIndex(of: item.id) else { return false }
        var updated = transform(items[i])
        guard updated != items[i] else { return false }
        updated.createdAt = Date()
        updated.refreshDerivedState()
        items.remove(at: i)
        removeContentDuplicates(of: &updated)
        items.insert(updated, at: 0)

        retentionPrunedRecordNames.remove(item.id.uuidString)
        if selectedItem == nil { selectFirst() }
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
        return true
    }

    /// Editing a clip's content can make it match another clip. One record per
    /// copied thing is the whole point of the single table, so content is
    /// unique across it rather than within a container: editing a clip until it
    /// matches another one has to leave one record behind, the same way
    /// capturing a duplicate does.
    private func removeContentDuplicates(of item: inout ClipItem) {
        let duplicates = items.filter {
            $0.id != item.id && $0.contentHash == item.contentHash && $0.sameContent(as: item)
        }
        guard !duplicates.isEmpty else { return }
        for dup in duplicates {
            if dup.inHistory { item.inHistory = true }
            if item.list == nil, let dupList = dup.list {
                item.list = dupList
                item.pinnedAt = dup.pinnedAt
            }
        }
        let ids = Set(duplicates.map(\.id))
        items.removeAll { ids.contains($0.id) }
        releaseFiles(of: duplicates)
    }

    func setTitle(_ title: String, for item: ClipItem) {
        guard let i = itemIndex(of: item.id) else { return }
        items[i].customTitle = title
        items[i].refreshDerivedState()
        scheduleSave()
    }

    // MARK: - Selection

    func selectFirst() {
        let first = visibleItems.first?.id
        guard selectedID != first else { return }
        selectedID = first
    }

    func selectionFlag(for id: UUID) -> SelectionFlag {
        if let flag = selectionFlags[id] { return flag }
        let flag = SelectionFlag()
        let selected = isSelected(id)
        flag.isSelected = selected
        selectionFlags[id] = flag
        if selected { activeSelectedIDs.insert(id) }
        return flag
    }

    /// Updates only the flags whose state actually flipped (`O(1)` for normal
    /// single-selection arrow navigation instead of scanning every cached flag).
    private func refreshSelectionFlags() {
        if multiSelectedIDs.isEmpty {
            let target = selectedID
            if activeSelectedIDs.count == 1, let only = activeSelectedIDs.first, only == target {
                if let target, let flag = selectionFlags[target], !flag.isSelected {
                    flag.isSelected = true
                }
                return
            }
            for oldID in activeSelectedIDs where oldID != target {
                if let flag = selectionFlags[oldID], flag.isSelected {
                    flag.isSelected = false
                }
            }
            activeSelectedIDs.removeAll(keepingCapacity: true)
            if let target {
                activeSelectedIDs.insert(target)
                if let flag = selectionFlags[target], !flag.isSelected {
                    flag.isSelected = true
                }
            }
            return
        }

        let targetIDs = multiSelectedIDs
        for oldID in activeSelectedIDs where !targetIDs.contains(oldID) {
            if let flag = selectionFlags[oldID], flag.isSelected {
                flag.isSelected = false
            }
        }
        for newID in targetIDs where !activeSelectedIDs.contains(newID) {
            if let flag = selectionFlags[newID], !flag.isSelected {
                flag.isSelected = true
            }
        }
        activeSelectedIDs = targetIDs
    }

    var effectiveSelectionIDs: Set<UUID> {
        if !multiSelectedIDs.isEmpty { return multiSelectedIDs }
        return selectedID.map { [$0] } ?? []
    }

    /// Position of `id` in the strip, for the ⌘1-⌘9 quick-paste hint.
    /// Returns a value past the hint range when the clip is not visible, so the
    /// hint simply does not render.
    ///
    /// Every card asks for this in its own body, so it must not walk the strip:
    /// the index is built alongside `visibleItems` and consulted here.
    func visibleIndex(of id: UUID) -> Int {
        if cachedVisibleItems == nil { _ = visibleItems }
        return cachedVisibleIndex[id] ?? Int.max
    }

    func isSelected(_ id: UUID) -> Bool {
        if multiSelectedIDs.isEmpty { return selectedID == id }
        return multiSelectedIDs.contains(id)
    }

    func select(_ id: UUID) {
        // One-click select has to be a no-op when it changes nothing. Clicking
        // an already-selected card used to write the same value back through
        // `@Observable`, which still invalidates every reader that asks for the
        // selection — the whole strip, since each card asks.
        let alreadyOnlySelection = selectedID == id
            && multiSelectedIDs.isEmpty
            && selectionAnchorID == id
        if isFastSelectionRun { isFastSelectionRun = false }
        guard !alreadyOnlySelection else { return }
        selectedID = id
        selectionAnchorID = id
        if !multiSelectedIDs.isEmpty { multiSelectedIDs = [] }
    }

    func toggleSelection(_ id: UUID) {
        _ = visibleItems
        guard cachedVisibleIndex[id] != nil else { return }
        if multiSelectedIDs.isEmpty, let sel = selectedID, sel != id,
           visibleItems.contains(where: { $0.id == sel }) {
            multiSelectedIDs = [sel]
        }
        if multiSelectedIDs.contains(id) {
            multiSelectedIDs.remove(id)
            if selectedID == id { selectedID = multiSelectedIDs.first ?? visibleItems.first?.id }
            if selectionAnchorID == id { selectionAnchorID = selectedID }
            if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
        } else {
            multiSelectedIDs.insert(id)
            selectedID = id
            if selectionAnchorID == nil { selectionAnchorID = id }
            if multiSelectedIDs.count == 1 { multiSelectedIDs = [] }
        }
    }

    func extendSelection(to id: UUID) {
        let items = visibleItems
        guard let targetIndex = cachedVisibleIndex[id] else { return }
        guard let anchor = selectionAnchorID ?? selectedID,
              let anchorIndex = cachedVisibleIndex[anchor] else {
            select(id)
            return
        }
        let range = items[min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)]
        multiSelectedIDs = Set(range.map(\.id))
        selectedID = id
        selectionAnchorID = anchor
        if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
    }

    func clearMultiSelection() {
        guard !multiSelectedIDs.isEmpty || selectionAnchorID != selectedID else { return }
        if !multiSelectedIDs.isEmpty { multiSelectedIDs = [] }
        selectionAnchorID = selectedID
    }

    /// Selects every clip the strip is showing. A single visible clip goes
    /// through `select` so the multi-selection set stays empty.
    func selectAllVisible() {
        let ids = visibleIDs
        guard let first = ids.first else { return }
        if ids.count == 1 {
            select(first)
            return
        }
        let all = Set(ids)
        if multiSelectedIDs == all { return }
        let anchor = selectedID.flatMap { all.contains($0) ? $0 : nil } ?? first
        multiSelectedIDs = all
        selectedID = anchor
        selectionAnchorID = anchor
    }

    private func reconcileMultiSelection() {
        guard !multiSelectedIDs.isEmpty else { return }
        let visible = Set(visibleItems.map(\.id))
        multiSelectedIDs.formIntersection(visible)
        if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
        if let anchor = selectionAnchorID, !visible.contains(anchor) {
            selectionAnchorID = selectedID
        }
        if let sel = selectedID, !visible.contains(sel) {
            selectedID = multiSelectedIDs.first ?? visibleItems.first?.id
        }
    }

    func prepareForBarPresentation(now: Date = Date(),
                                   refreshDateThreshold: TimeInterval = 5,
                                   resetScroll: Bool = true) {
        applyRetentionPolicy()
        if abs(now.timeIntervalSince(presentationDate)) >= refreshDateThreshold {
            presentationDate = now
        }
        clearMultiSelection()
        if resetScroll {
            barPresentationToken &+= 1
        }
        selectFirst()
        refreshSelectionFlags()
        warmPreviews()
    }

    private func warmPreviews() {
        var pending: [ClipItem] = []
        for item in visibleItems where ClipPreviewProvider.showsImage(item) {
            pending.append(item)
            if pending.count == 16 { break }
        }
        ClipPreviewProvider.warm(pending)
    }

    func moveSelection(by delta: Int) {
        if !multiSelectedIDs.isEmpty { multiSelectedIDs = [] }
        let items = visibleItems
        guard !items.isEmpty else { return }
        guard let id = selectedID, let idx = cachedVisibleIndex[id] else {
            let first = items[0].id
            if selectedID != first { selectedID = first }
            if selectionAnchorID != selectedID { selectionAnchorID = selectedID }
            return
        }
        let next = max(0, min(items.count - 1, idx + delta))
        guard next != idx else { return }
        selectedID = items[next].id
        selectionAnchorID = selectedID
        beginFastSelectionRun()
    }

    /// Starts (or extends) the window where scroll requests snap rather than
    /// animate, so a held arrow key produces one visible move instead of a
    /// pile of half-finished ones.
    private func beginFastSelectionRun() {
        if !isFastSelectionRun { isFastSelectionRun = true }
        fastSelectionReset?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            self?.isFastSelectionRun = false
        }
        fastSelectionReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: reset)
    }

    // MARK: - Images

    var imagesDirectory: URL { imagesDir }

    nonisolated static func writeImage(_ data: Data, to directory: URL) -> String? {
        writeBlob(data, ext: "png", to: directory)
    }

    func imageURL(for item: ClipItem) -> URL? {
        guard let name = item.imageFileName else { return nil }
        return imagesDir.appendingPathComponent(name)
    }

    func loadImage(for item: ClipItem) -> NSImage? {
        guard let url = imageURL(for: item) else { return nil }
        return NSImage(contentsOf: url)
    }

    func storeImageData(_ data: Data) -> String? {
        Self.writeImage(data, to: imagesDir)
    }

    /// Every file name a surviving clip or an undoable deletion still points
    /// at. Built once per batch: checking file by file walked the whole table
    /// for each removed clip, which made Clear History quadratic.
    private func liveFileNames() -> Set<String> {
        var names = undoStack.retainedFileNames
        for item in items { names.formUnion(item.ownedFileNames) }
        return names
    }

    /// Deletes the files a batch of removed clips owns, keeping anything a
    /// surviving clip or an undoable deletion still uses. Unlinking runs on
    /// `saveQueue` so bulk deletes and Clear History never stall the main thread.
    private func releaseFiles(of removed: [ClipItem]) {
        guard !removed.isEmpty else { return }
        let live = liveFileNames()
        var urls: [URL] = []
        urls.reserveCapacity(removed.count)
        for item in removed {
            for blob in item.blobFileNames where !live.contains(blob) {
                urls.append(blobsDir.appendingPathComponent(blob))
            }
            guard let image = item.imageFileName, !live.contains(image) else { continue }
            urls.append(imagesDir.appendingPathComponent(image))
        }
        guard !urls.isEmpty else { return }
        saveQueue.async {
            let fm = FileManager.default
            for url in urls { try? fm.removeItem(at: url) }
        }
    }

    /// Removes sidecar and image files no clip points at.
    ///
    /// Needed once for the text bodies earlier builds never deleted, and cheap
    /// enough to keep at every launch. Files under an hour old are left alone:
    /// with iCloud Drive, a clip recorded on the other Mac can arrive after its
    /// file does, and the file has to survive the gap.
    nonisolated static func pruneOrphans(in directories: [URL], live: Set<String>, modifiedBefore cutoff: Date) {
        let fm = FileManager.default
        for directory in directories {
            guard let files = try? fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for file in files where !live.contains(file.lastPathComponent) {
                guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate,
                      modified < cutoff else { continue }
                try? fm.removeItem(at: file)
            }
        }
    }

    var blobsDirectory: URL { blobsDir }

    func fullText(for item: ClipItem) -> String? {
        switch item.type {
        case .image:
            return nil
        case .color:
            return item.colorHex
        case .file:
            return item.plainText
        case .text, .richText, .link:
            if item.textFileName == nil, let text = item.text { return text }
            if let name = item.textFileName,
               let data = blobData(named: name),
               let string = String(data: data, encoding: .utf8) {
                return string
            }
            return item.text ?? item.textPrefix
        }
    }

    func blobData(named name: String?) -> Data? {
        guard let name else { return nil }
        return try? Data(contentsOf: blobsDir.appendingPathComponent(name), options: .mappedIfSafe)
    }

    func blobByteCount(named name: String?) -> Int? {
        guard let name else { return nil }
        let values = try? blobsDir.appendingPathComponent(name)
            .resourceValues(forKeys: [.fileSizeKey])
        return values?.fileSize
    }

    func storeBlob(_ data: Data, ext: String) -> String? {
        Self.writeBlob(data, ext: ext, to: blobsDir)
    }

    nonisolated static func writeBlob(_ data: Data, ext: String, to directory: URL) -> String? {
        let name = "\(UUID().uuidString).\(ext)"
        let url = directory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return name
        } catch { return nil }
    }

    /// Drops the blobs an edit replaced, unless something else still points at them.
    private func deleteBlobsIfUnused(_ names: [String?]) {
        let live = liveFileNames()
        let urls = names.compactMap { name -> URL? in
            guard let name, !live.contains(name) else { return nil }
            return blobsDir.appendingPathComponent(name)
        }
        guard !urls.isEmpty else { return }
        saveQueue.async {
            let fm = FileManager.default
            for url in urls { try? fm.removeItem(at: url) }
        }
    }

    private func spill(_ item: inout ClipItem) {
        if let data = item.pendingRTF {
            item.rtfFileName = storeBlob(data, ext: "rtf") ?? item.rtfFileName
            item.pendingRTF = nil
        }
        if let data = item.pendingHTML {
            item.htmlFileName = storeBlob(data, ext: "html") ?? item.htmlFileName
            item.pendingHTML = nil
        }
        let spillsText = item.textFileName == nil && item.text?.isEmpty == false
            && (item.type == .text || item.type == .richText || item.type == .link)
        if spillsText, let text = item.text, let name = storeBlob(Data(text.utf8), ext: "txt") {
            item.textFileName = name
            item.text = nil
        }
    }

    @discardableResult
    private func spillPendingRichText() -> Bool {
        var spilled = false
        for index in items.indices where items[index].pendingRTF != nil
            || items[index].pendingHTML != nil
            || (items[index].textFileName == nil && items[index].text?.isEmpty == false
                && (items[index].type == .text || items[index].type == .richText || items[index].type == .link)) {
            spill(&items[index])
            spilled = true
        }
        return spilled
    }

    // MARK: - Persistence

    private struct Snapshot: Codable {
        var items: [ClipItem]
        var pinboards: [Pinboard]
        /// Ids deleted on the Mac that wrote the file, with when. Absent in
        /// files from earlier builds.
        var deleted: [String: Date]

        init(items: [ClipItem], pinboards: [Pinboard], deleted: [String: Date]) {
            self.items = items
            self.pinboards = pinboards
            self.deleted = deleted
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            items = try c.decode([ClipItem].self, forKey: .items)
            pinboards = try c.decode([Pinboard].self, forKey: .pinboards)
            deleted = try c.decodeIfPresent([String: Date].self, forKey: .deleted) ?? [:]
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        let data: Data
        do {
            data = try Data(contentsOf: storeURL)
        } catch {
            // The file is there but cannot be read - an iCloud Drive folder
            // still downloading, a permission problem. History is unknown, so
            // nothing may overwrite it.
            storeIsReadOnly = true
            launchNotice = L("Couldn't read your clipboard history. Nothing will be saved until Pesty is relaunched.")
            return
        }
        let snap: Snapshot
        do {
            snap = try JSONDecoder().decode(Snapshot.self, from: data)
        } catch {
            // Readable bytes that are not this app's format. Keep them under a
            // new name: writing an empty store over them is how a damaged file
            // turns into a lost history.
            guard let name = Self.quarantine(storeAt: storeURL) else {
                storeIsReadOnly = true
                launchNotice = L("Couldn't read your clipboard history. Nothing will be saved until Pesty is relaunched.")
                return
            }
            launchNotice = L("Your clipboard history was unreadable and has been set aside as %@.", name)
            return
        }
        var loadedBoards = snap.pinboards
        // Boards used to be created in one fixed blue that predates the
        // palette. Moving them onto the palette's blue keeps every board
        // showing a selected swatch, and the two are close enough that no board
        // visibly changes color.
        for i in loadedBoards.indices where loadedBoards[i].colorHex.uppercased() == "#5B8DEF" {
            loadedBoards[i].colorHex = "#007AFF"
        }
        var loadedItems = snap.items
        loadedItems.sort { $0.createdAt > $1.createdAt }
        Self.unpinOrphanedClips(&loadedItems, boards: loadedBoards)
        pinboards = loadedBoards
        items = loadedItems
        tombstones = snap.deleted
        if spillPendingRichText() { saveNow() }
        selectFirst()

        let live = liveFileNames()
        let directories = [blobsDir, imagesDir]
        saveQueue.async {
            Self.pruneOrphans(in: directories, live: live, modifiedBefore: Date().addingTimeInterval(-3600))
        }
    }

    /// Moves an undecodable store aside so the next save cannot overwrite it.
    nonisolated static func quarantine(storeAt url: URL) -> String? {
        let name = "store.corrupt-\(Int(Date().timeIntervalSince1970)).json"
        let target = url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: url, to: target)
            return name
        } catch {
            return nil
        }
    }

    /// A clip pointing at a board that no longer exists falls back to history
    /// if it is in history, or is dropped if it was pinboard-only.
    private static func unpinOrphanedClips(_ clips: inout [ClipItem], boards: [Pinboard]) {
        let boardIDs = Set(boards.map(\.id))
        for i in clips.indices where clips[i].list.map({ !boardIDs.contains($0) }) == true {
            clips[i].list = nil
            clips[i].pinnedAt = nil
        }
        clips.removeAll { !$0.inHistory && $0.list == nil }
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveInBackground() }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// The debounced save: encodes and writes off the main thread.
    private func saveInBackground() {
        saveWorkItem = nil
        guard !storeIsReadOnly else { return }
        let snapshot = Snapshot(items: items, pinboards: pinboards, deleted: tombstones)
        let url = storeURL
        saveQueue.async {
            Self.write(snapshot, to: url)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .pestyStoreDidSave, object: nil)
            }
        }
    }

    /// Writes before returning, for the moments the file has to be on disk
    /// when the call ends: quitting, and the merges that hand a result to the
    /// other Mac. It goes through the same serial queue, so a background save
    /// already under way cannot land after this one.
    func saveNow() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard !storeIsReadOnly else { return }
        let snapshot = Snapshot(items: items, pinboards: pinboards, deleted: tombstones)
        let url = storeURL
        saveQueue.sync { Self.write(snapshot, to: url) }
        NotificationCenter.default.post(name: .pestyStoreDidSave, object: nil)
    }

    private nonisolated static func write(_ snapshot: Snapshot, to url: URL) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        let digest = SHA256.hash(data: data)
        lastWrittenDigest.withLock { $0 = digest }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Remote (CloudKit) apply

    /// Applies decoded CloudKit clips. The record's `container` field carries
    /// the pin: `history` for a clip that is only in history, a pinboard UUID
    /// for one that is also on that board. That is exactly `ClipItem.list`.
    func applyRemote(clips: [(ClipItem, container: String, imageSourceURL: URL?)]) {
        guard !clips.isEmpty else { return }
        for entry in clips {
            var item = entry.0
            // The per-app exclusion list is local to each Mac and is not synced, so a
            // clip from an ignored app copied on another device would otherwise arrive
            // here and land in history anyway. A privacy filter that leaks across
            // devices is not a privacy filter.
            guard !Settings.shared.isIgnoringSourceApp(item.sourceBundleID) else { continue }
            if let src = entry.imageSourceURL, let name = item.imageFileName {
                let dst = imagesDir.appendingPathComponent(name)
                try? FileManager.default.removeItem(at: dst)
                try? FileManager.default.copyItem(at: src, to: dst)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
            }
            if entry.container == "history" {
                item.list = nil
            } else if let boardID = UUID(uuidString: entry.container) {
                if !pinboards.contains(where: { $0.id == boardID }) {
                    pinboards.append(Pinboard(id: boardID, name: "Pinboard"))
                }
                item.list = boardID
            } else {
                continue
            }
            applyRemoteClip(item)
        }
        trimHistory()
        spillPendingRichText()
        if selectedID == nil { selectFirst() }
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    func applyRemoteDeletes(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        let set = Set(ids)
        var removed = items.filter { set.contains($0.id) }
        items.removeAll { set.contains($0.id) }
        pinboards.removeAll { set.contains($0.id) }
        if case .pinboard(let cur) = source, set.contains(cur) { source = .history }
        // Clips on a board that just disappeared stay in history if they were
        // there; pinboard-only clips are dropped with the board.
        var nextItems: [ClipItem] = []
        nextItems.reserveCapacity(items.count)
        for var item in items {
            if item.list.map({ set.contains($0) }) == true {
                item.list = nil
                item.pinnedAt = nil
            }
            if !item.inHistory && item.list == nil {
                removed.append(item)
            } else {
                nextItems.append(item)
            }
        }
        items = nextItems
        releaseFiles(of: removed)
        if let sel = selectedID, set.contains(sel) { selectFirst() }
        reconcileMultiSelection()
        bumpStripAnimationIfVisible()
        scheduleSave()
    }

    /// Upserts pinboard name/color only; item membership syncs through clip records.
    func applyRemote(pinboards boards: [Pinboard]) {
        guard !boards.isEmpty else { return }
        for b in boards {
            if let i = pinboards.firstIndex(where: { $0.id == b.id }) {
                pinboards[i].name = b.name
                pinboards[i].colorHex = b.colorHex
            } else {
                pinboards.append(Pinboard(id: b.id, name: b.name, colorHex: b.colorHex))
            }
        }
        scheduleSave()
    }

    private func applyRemoteClip(_ item: ClipItem) {
        let replaced = items.filter { $0.id == item.id }
        let preservedInHistory: Bool? = replaced.first.flatMap { existing in
            existing.createdAt == item.createdAt && item.list != nil ? existing.inHistory : nil
        }
        items.removeAll { $0.id == item.id }
        // Content is unique across the whole table, not per container, so a
        // remote copy of something already held has to collapse into one
        // record - whichever copy is newer wins.
        if let dupIdx = duplicateIndex(of: item) {
            let dup = items[dupIdx]
            if dup.createdAt >= item.createdAt {
                releaseFiles(of: [item] + replaced)
                return
            }
            items.remove(at: dupIdx)
            releaseFiles(of: [dup])
        }
        var incoming = item
        if let preservedInHistory { incoming.inHistory = preservedInHistory }
        spill(&incoming)
        items.insert(incoming, at: Self.historyInsertionIndex(for: incoming, in: items))
        retentionPrunedRecordNames.remove(item.id.uuidString)
        // Same-id replace: drop the old files unless something still uses them.
        releaseFiles(of: replaced)
    }

    func setICloudSync(_ enabled: Bool) {
        stopWatching()
        let target = (enabled ? ClipboardStore.iCloudBase : ClipboardStore.localBase) ?? ClipboardStore.localBase
        let newImages = target.appendingPathComponent("images", isDirectory: true)
        let newBlobs = target.appendingPathComponent("blobs", isDirectory: true)
        let newStore = target.appendingPathComponent("store.json")
        let fm = FileManager.default
        try? fm.createDirectory(at: newImages, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.createDirectory(at: newBlobs, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])

        copyFiles(from: imagesDir, to: newImages, extensions: ["png"])
        copyFiles(from: blobsDir, to: newBlobs, extensions: ["rtf", "html", "txt"])
        baseDir = target; imagesDir = newImages; blobsDir = newBlobs; storeURL = newStore

        // A store already in the target folder came from another Mac or an
        // earlier session: merge it rather than overwrite it.
        if let data = try? Data(contentsOf: newStore),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            mergeExternal(snap)
        } else {
            saveNow()
        }
        prepareDirectories()
        if enabled { startWatching() }
    }

    private func copyFiles(from src: URL, to dst: URL, extensions: Set<String>) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) else { return }
        for file in files where extensions.contains(file.pathExtension) {
            let target = dst.appendingPathComponent(file.lastPathComponent)
            if !fm.fileExists(atPath: target.path) { try? fm.copyItem(at: file, to: target) }
        }
    }

    /// One clip per copied thing, newest copy first.
    ///
    /// The merge is a union: a clip one side holds and the other does not is
    /// kept, because "absent" means "not seen here yet" far more often than
    /// "deleted". A tombstone is the one thing that means deleted, and it only
    /// counts against a clip the shared file no longer lists - so an undo, or
    /// a re-copy of the same thing, revives the clip on every Mac.
    ///
    /// ponytail: a Mac saving state from before a deletion can revive the
    /// clip. A per-Mac revision counter would order those writes; the union
    /// keeps the data rather than lose it.
    nonisolated static func mergeClips(local: [ClipItem],
                                       remote: [ClipItem],
                                       tombstones: [String: Date]) -> [ClipItem] {
        let remoteIDs = Set(remote.map(\.id))
        // Newest first; on a tie the local copy comes first and wins below.
        let ordered = (local + remote).enumerated().sorted { lhs, rhs in
            lhs.element.createdAt == rhs.element.createdAt
                ? lhs.offset < rhs.offset
                : lhs.element.createdAt > rhs.element.createdAt
        }
        var ids = Set<UUID>()
        var hashes = Set<UInt64>()
        var merged: [ClipItem] = []
        for (_, clip) in ordered {
            if tombstones[clip.id.uuidString] != nil, !remoteIDs.contains(clip.id) { continue }
            guard ids.insert(clip.id).inserted, hashes.insert(clip.contentHash).inserted else { continue }
            merged.append(clip)
        }
        return merged
    }

    private func mergeExternal(_ snap: Snapshot) {
        let mergedTombstones = tombstones.merging(snap.deleted) { max($0, $1) }
        let remoteBoardIDs = Set(snap.pinboards.map(\.id))
        var boards = pinboards.filter { board in
            mergedTombstones[board.id.uuidString] == nil || remoteBoardIDs.contains(board.id)
        }
        for board in snap.pinboards where !boards.contains(where: { $0.id == board.id }) {
            boards.append(board)
        }
        var clips = Self.mergeClips(local: items, remote: snap.items, tombstones: mergedTombstones)
        Self.unpinOrphanedClips(&clips, boards: boards)

        // Nothing new: do not write, or two Macs answer each other's saves
        // forever.
        guard clips != items || boards != pinboards || mergedTombstones != tombstones else { return }
        items = clips
        pinboards = boards
        tombstones = mergedTombstones
        if case .pinboard(let current) = source, !boards.contains(where: { $0.id == current }) {
            source = .history
        }
        trimHistory()
        spillPendingRichText()
        if selectedItem == nil { selectFirst() }
        reconcileMultiSelection()
        saveNow()
    }

    private func recordTombstones(_ ids: some Sequence<UUID>, at date: Date = Date()) {
        for id in ids { tombstones[id.uuidString] = date }
        let cutoff = date.addingTimeInterval(-Self.tombstoneRetention)
        tombstones = tombstones.filter { $0.value >= cutoff }
    }

    private func startWatching() {
        stopWatching()
        let fd = open(storeURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            // Saves are atomic, so every event - the other Mac's and this
            // app's own - leaves the descriptor on a replaced file. Re-arm
            // first: returning early used to leave the watch dead for the rest
            // of the session.
            self.startWatching()
            let url = self.storeURL
            // Read, hash-check, and decode off the main thread so iCloud Drive
            // sync events never hitch the bar.
            self.saveQueue.async { [weak self] in
                guard let data = try? Data(contentsOf: url) else { return }
                let digest = SHA256.hash(data: data)
                if digest == Self.lastWrittenDigest.withLock({ $0 }) { return }
                guard let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
                DispatchQueue.main.async {
                    self?.mergeExternal(snap)
                }
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileWatch = src
    }

    private func stopWatching() {
        fileWatch?.cancel()
        fileWatch = nil
    }
}
