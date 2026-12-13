import AppKit
import XCTest
@testable import Pesty

@MainActor
final class HistoryPinboardDeletionTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var originalDeletePermanently = false

    override func setUp() {
        super.setUp()
        originalDeletePermanently = Settings.shared.deletePermanently
        Settings.shared.deletePermanently = false
    }

    override func tearDown() {
        Settings.shared.deletePermanently = originalDeletePermanently
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeStore() throws -> (ClipboardStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pesty-delete-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return (ClipboardStore(directory: dir), dir)
    }

    // MARK: - Bulk delete alert Enter confirmation

    func testBulkDeleteAlertSupportsReturnToConfirmAndEscapeToCancel() {
        _ = NSApplication.shared

        for noUndo in [false, true] {
            let alert = AppController.makeBulkDeleteAlert(
                count: 5,
                noUndo: noUndo,
                preservesPinnedInHistory: true
            )
            alert.layout()

            XCTAssertEqual(alert.buttons.count, 2)
            XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r",
                           "Confirm button must accept Return after layout (noUndo=\(noUndo))")
            XCTAssertFalse(alert.buttons[0].hasDestructiveAction,
                           "hasDestructiveAction causes AppKit to strip the Return key equivalent")
            XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1B}",
                           "Cancel button must accept Escape")
            XCTAssertTrue(alert.informativeText.contains(L("Pinned clips stay on their pinboards.")))
        }
    }

    // MARK: - Clipboard History deletion preserves pinned items on pinboards

    func testSelectAllDeleteInHistoryKeepsPinnedItemsOnPinboardAndEmptiesHistory() throws {
        let (store, _) = try makeStore()
        let board = store.addPinboard(name: "Work")

        let a = ClipItem(type: .text, text: "unpinned-1", createdAt: Date(timeIntervalSince1970: 100))
        let b = ClipItem(type: .text, text: "pinned-important", createdAt: Date(timeIntervalSince1970: 200))
        let c = ClipItem(type: .text, text: "unpinned-2", createdAt: Date(timeIntervalSince1970: 300))
        store.addCaptured(a)
        store.addCaptured(b)
        store.addCaptured(c)
        store.saveToPinboard(b, boardID: board.id)

        store.source = .history
        store.selectAllVisible()
        XCTAssertEqual(store.visibleItems.count, 3)

        // Delete all selected clips in Clipboard History (even permanently).
        store.delete(items: store.visibleItems, permanently: true)

        // Clipboard History tab is now empty.
        XCTAssertTrue(store.visibleItems.isEmpty)

        // The pinned clip survived on its pinboard with its full text intact.
        store.source = .pinboard(board.id)
        XCTAssertEqual(store.visibleItems.map(\.id), [b.id])
        XCTAssertFalse(store.visibleItems[0].inHistory)
        XCTAssertEqual(store.fullText(for: store.visibleItems[0]), "pinned-important")

        // Unpinned clips were genuinely deleted from the underlying store.
        XCTAssertEqual(store.items.map(\.id), [b.id])
    }

    func testUndoAfterSelectAllDeleteInHistoryRestoresBothUnpinnedAndPinnedClips() throws {
        let (store, _) = try makeStore()
        let board = store.addPinboard(name: "Work")

        let a = ClipItem(type: .text, text: "first", createdAt: Date(timeIntervalSince1970: 100))
        let b = ClipItem(type: .text, text: "pinned", createdAt: Date(timeIntervalSince1970: 200))
        store.addCaptured(a)
        store.addCaptured(b)
        store.saveToPinboard(b, boardID: board.id)

        store.source = .history
        store.delete(items: store.visibleItems)
        XCTAssertTrue(store.visibleItems.isEmpty)
        XCTAssertTrue(store.hasUndoableDeletion)

        XCTAssertTrue(store.undoLastDelete())
        XCTAssertEqual(store.visibleItems.map(\.id), [b.id, a.id])
        XCTAssertEqual(store.item(withID: b.id)?.list, board.id)
        XCTAssertEqual(store.item(withID: b.id)?.inHistory, true)
    }

    func testClearHistoryEmptiesHistoryWhileKeepingPinnedItemsOnPinboard() throws {
        let (store, _) = try makeStore()
        let board = store.addPinboard(name: "Refs")

        let a = ClipItem(type: .text, text: "temp", createdAt: Date(timeIntervalSince1970: 100))
        let b = ClipItem(type: .text, text: "keep-me", createdAt: Date(timeIntervalSince1970: 200))
        store.addCaptured(a)
        store.addCaptured(b)
        store.saveToPinboard(b, boardID: board.id)

        store.source = .history
        store.clearHistory()

        XCTAssertTrue(store.visibleItems.isEmpty, "Clipboard History should be empty after Clear History")

        store.source = .pinboard(board.id)
        XCTAssertEqual(store.visibleItems.map(\.id), [b.id])
        XCTAssertEqual(store.fullText(for: store.visibleItems[0]), "keep-me")
    }

    // MARK: - Pinboard deletion and two-step Undo

    func testDeletingFromPinboardKeepsHistoryCopyAndDeletesPinboardOnlyItem() throws {
        let (store, _) = try makeStore()
        let board = store.addPinboard(name: "Work")

        let both = ClipItem(type: .text, text: "in-both", createdAt: Date(timeIntervalSince1970: 100))
        let pinOnly = ClipItem(type: .text, text: "pin-only", createdAt: Date(timeIntervalSince1970: 200))
        store.addCaptured(both)
        store.addCaptured(pinOnly)
        store.saveToPinboard(both, boardID: board.id)
        store.saveToPinboard(pinOnly, boardID: board.id)

        // Step 1: remove pinOnly from Clipboard History so it becomes pinboard-only.
        store.source = .history
        store.delete(pinOnly)
        XCTAssertEqual(store.visibleItems.map(\.id), [both.id])
        XCTAssertEqual(store.item(withID: pinOnly.id)?.inHistory, false)

        // Step 2: switch to pinboard and delete both items.
        store.source = .pinboard(board.id)
        store.delete(items: store.visibleItems)
        XCTAssertTrue(store.visibleItems.isEmpty)

        // `both` stays in Clipboard History (unpinned); `pinOnly` is removed completely.
        XCTAssertNil(store.item(withID: pinOnly.id))
        store.source = .history
        XCTAssertEqual(store.visibleItems.map(\.id), [both.id])
        XCTAssertNil(store.item(withID: both.id)?.list)

        // First Undo restores both items to the pinboard, keeping `pinOnly` out of history.
        XCTAssertTrue(store.undoLastDelete())
        XCTAssertEqual(store.visibleItems.map(\.id), [both.id])
        store.source = .pinboard(board.id)
        XCTAssertEqual(Set(store.visibleItems.map(\.id)), [both.id, pinOnly.id])
        XCTAssertEqual(store.item(withID: pinOnly.id)?.inHistory, false)

        // Second Undo restores `pinOnly` back into Clipboard History as well.
        XCTAssertTrue(store.undoLastDelete())
        store.source = .history
        XCTAssertEqual(store.visibleItems.map(\.id), [pinOnly.id, both.id])
    }

    func testRecopyingPinboardOnlyClipBringsItBackToHistoryWithoutDuplicating() throws {
        let (store, _) = try makeStore()
        let board = store.addPinboard(name: "Work")

        let item = ClipItem(type: .text, text: "reusable", createdAt: Date(timeIntervalSince1970: 100))
        store.addCaptured(item)
        store.saveToPinboard(item, boardID: board.id)

        store.source = .history
        store.delete(item, permanently: true)
        XCTAssertTrue(store.visibleItems.isEmpty)

        // Re-copying the same text revives history membership and keeps the pinboard.
        let recopied = ClipItem(type: .text, text: "reusable", createdAt: Date(timeIntervalSince1970: 500))
        store.addCaptured(recopied)

        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.visibleItems.map(\.id), [item.id])
        XCTAssertEqual(store.item(withID: item.id)?.list, board.id)
        XCTAssertEqual(store.item(withID: item.id)?.inHistory, true)
    }

    func testDeletePinboardKeepsHistoryItemsAndDropsPinboardOnlyItems() throws {
        let (store, _) = try makeStore()
        let board = store.addPinboard(name: "Temp")

        let inHistory = ClipItem(type: .text, text: "in-history", createdAt: Date(timeIntervalSince1970: 100))
        let pinOnly = ClipItem(type: .text, text: "pin-only", createdAt: Date(timeIntervalSince1970: 200))
        store.addCaptured(inHistory)
        store.addCaptured(pinOnly)
        store.saveToPinboard(inHistory, boardID: board.id)
        store.saveToPinboard(pinOnly, boardID: board.id)

        store.source = .history
        store.delete(pinOnly, permanently: true)

        store.deletePinboard(board.id)

        XCTAssertEqual(store.items.map(\.id), [inHistory.id])
        XCTAssertNil(store.item(withID: inHistory.id)?.list)
        XCTAssertEqual(store.visibleItems.map(\.id), [inHistory.id])
    }

    func testUnpinningPinboardOnlyItemDoesNotLeaveOrphanAndIsUndoable() throws {
        let (store, _) = try makeStore()
        let board = store.addPinboard(name: "Work")

        let item = ClipItem(type: .text, text: "only-on-board", createdAt: Date(timeIntervalSince1970: 100))
        store.addCaptured(item)
        store.saveToPinboard(item, boardID: board.id)

        store.source = .history
        store.delete(item, permanently: true)

        store.source = .pinboard(board.id)
        store.removeFromPinboard(item)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.visibleItems.isEmpty)

        XCTAssertTrue(store.undoLastDelete())
        XCTAssertEqual(store.visibleItems.map(\.id), [item.id])
        XCTAssertEqual(store.item(withID: item.id)?.inHistory, false)
    }

    // MARK: - Persistence round-trip

    func testPinboardOnlyStatePersistsAcrossReload() throws {
        let (store, dir) = try makeStore()
        let board = store.addPinboard(name: "Saved")

        let item = ClipItem(type: .text, text: "persisted-pin", createdAt: Date(timeIntervalSince1970: 100))
        store.addCaptured(item)
        store.saveToPinboard(item, boardID: board.id)
        store.source = .history
        store.delete(item, permanently: true)
        store.saveNow()

        let reloaded = ClipboardStore(directory: dir)
        reloaded.source = .history
        XCTAssertTrue(reloaded.visibleItems.isEmpty)
        reloaded.source = .pinboard(board.id)
        XCTAssertEqual(reloaded.visibleItems.map(\.id), [item.id])
        XCTAssertFalse(reloaded.visibleItems[0].inHistory)
        XCTAssertEqual(reloaded.fullText(for: reloaded.visibleItems[0]), "persisted-pin")
    }
}
