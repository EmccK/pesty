import AppKit
import SwiftUI
import Carbon.HIToolbox

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static let shared = AppController()

    let store = ClipboardStore.shared
    let monitor = ClipboardMonitor()
    private let copyToast = CopyToastController()

    private var barController: BarWindowController?
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var previewWindow: NSWindow?
    private var previewedItemID: UUID?
    private var keyMonitor: Any?
    #if !MAS
    private var notedBlockedDirectPaste = false
    #endif

    private(set) var previousApp: NSRunningApplication?
    private(set) var lastActiveApp: NSRunningApplication?

    var suppressAutoHide = false

    /// Tracks when a left mouse-down on Pesty's own status-bar button triggered
    /// `windowDidResignKey` auto-hide before the matching `leftMouseUp` fires
    /// `statusItemClicked()`. Consuming it on that `leftMouseUp` prevents a
    /// single click to close from bouncing the bar immediately back open.
    private var statusItemAutoHideDeadline: CFTimeInterval = 0
    static let statusItemAutoHideWindow: CFTimeInterval = 0.6

    /// Set once `barDidHide()` has reset the bar to its opening state while off
    /// screen, so a quick re-open avoids firing duplicate `@Observable` writes
    /// on frame 0 of the slide.
    private var barStateCleanWhileHidden = false
    /// Deferred off-screen layout after `barDidHide()` completes, cancelled if
    /// the user re-opens immediately during rapid toggling.
    private var pendingHiddenLayout: DispatchWorkItem?
    private static let hiddenLayoutDelay: TimeInterval = 0.08

    /// When the search query last became empty via the keyboard. A bare
    /// Backspace deletes the selected clip, and the keystroke that clears the
    /// query must stay unambiguously separate from the keystroke that deletes.
    private var searchClearedAt: Date = .distantPast
    private static let deleteAfterSearchClearCooldown: TimeInterval = 0.6

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)

        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        NotificationCenter.default.addObserver(
            self, selector: #selector(languageDidChange),
            name: .pestyLanguageDidChange, object: nil)

        monitor.start()

        HotKeyCenter.shared.onTrigger = { [weak self] in self?.toggleBar() }
        HotKeyCenter.shared.start()

        setMenuBarIconVisible(Settings.shared.showMenuBarIcon)

        // A card's band color comes from sampling its source app's icon, which
        // costs a few milliseconds per app on the main thread. Do it here, one
        // app per turn, rather than during the first bar presentation.
        AppIconProvider.warmCache(for: store.items.compactMap(\.sourceBundleID))
        prewarmBar()

        if let notice = store.launchNotice {
            copyToast.show(message: notice, symbol: "exclamationmark.triangle.fill", linger: 8)
        }

        if Settings.shared.launchAtLogin { LaunchAtLogin.set(enabled: true) }

        #if MAS
        // CKSyncEngine handles the push payloads itself; the app only registers.
        NSApplication.shared.registerForRemoteNotifications()
        if Settings.shared.cloudKitSync { CloudSyncService.shared.start() }
        #endif

        if CommandLine.arguments.contains("--demo") {
            store.seedDemo()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.showBar()
            }
            return
        }

        if !Settings.shared.onboarded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.showSettings()
            }
            Settings.shared.onboarded = true
        }
    }

    @objc private func appActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastActiveApp = app
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.forgetDeletions()
        store.saveNow()
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === previewWindow {
            previewedItemID = nil
        }
    }

    /// Reopening from Finder, Spotlight, or the Dock surfaces the app.
    ///
    /// The escape hatch comes first: Pesty is an accessory app, so with the status
    /// item hidden there is no Dock icon, no window, and no menu - and if the global
    /// hotkey failed to register because another app already owns the combination,
    /// there is no way back in at all short of deleting the preference from Terminal.
    /// Opening Pesty again brings the icon back and shows Settings so the user can
    /// fix whatever forced the relaunch.
    ///
    /// A normal reopen shows the Paste Bar - the primary interface should be
    /// discoverable without the keyboard shortcut. `hasVisibleWindows` cannot be
    /// trusted for that decision because the bar is an NSPanel, so ask the explicit
    /// presentation state instead; a duplicate reopen event coalesces naturally
    /// because `isPresented` flips as soon as the first show begins.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !Settings.shared.showMenuBarIcon {
            Settings.shared.showMenuBarIcon = true
            setMenuBarIconVisible(true)
            showSettings()
            return true
        }
        if barController?.isPresented != true {
            showBar()
        }
        return true
    }

    private func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("About Pesty"), action: #selector(menuAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Settings…"), action: #selector(menuSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Hide Pesty"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: L("Quit Pesty"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L("Edit"))
        editMenu.addItem(withTitle: L("Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: L("Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L("Select All"), action: #selector(menuSelectAll(_:)), keyEquivalent: "a").target = self
        editMenu.addItem(.separator())
        let find = editMenu.addItem(withTitle: L("Find…"),
                                    action: #selector(NSTextView.performTextFinderAction(_:)),
                                    keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L("Window"))
        windowMenu.addItem(withTitle: L("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: L("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    private func setupStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusItemIcon(item)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
    }

    /// True when the pointer currently sits over Pesty's menu-bar status button.
    var isPointerOnStatusItemButton: Bool {
        guard let button = statusItem?.button,
              let buttonWindow = button.window else { return false }
        let rectInWindow = button.convert(button.bounds, to: nil)
        let rectOnScreen = buttonWindow.convertToScreen(rectInWindow)
        return NSMouseInRect(NSEvent.mouseLocation, rectOnScreen, false)
    }

    func noteBarAutoHiddenByStatusItemClick(now: CFTimeInterval = CACurrentMediaTime()) {
        statusItemAutoHideDeadline = now + Self.statusItemAutoHideWindow
    }

    /// Consumes a pending status-item auto-hide mark so the matching `leftMouseUp`
    /// completes the close instead of toggling the bar straight back open.
    func consumeStatusItemAutoHide(now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard statusItemAutoHideDeadline > 0 else { return false }
        let active = now <= statusItemAutoHideDeadline
        statusItemAutoHideDeadline = 0
        return active
    }

    /// A left click toggles the bar; a right or Control-click opens the menu,
    /// matching Paste's `StatusItem.statusItemAction` (`leftMouseUp` / `rightMouseUp`).
    /// A status item with a permanent `menu` never sends its action, so the
    /// menu is attached only for the duration of this click. `performClick`
    /// runs the menu's tracking loop and returns once it closes.
    @objc private func statusItemClicked() {
        guard let item = statusItem else { return }
        let event = NSApp.currentEvent
        let isMenuTrigger = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
            || event?.modifierFlags.contains(.control) == true
        guard isMenuTrigger else {
            if consumeStatusItemAutoHide() { return }
            toggleBar()
            return
        }
        statusItemAutoHideDeadline = 0
        item.menu = makeStatusMenu()
        item.button?.performClick(nil)
        item.menu = nil
    }

    /// Built per click, so the pause title, the hotkey, and the language are
    /// always current.
    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: L("Open Pesty   %@", Settings.shared.hotkeyDisplay),
                     action: #selector(menuOpen), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L("Settings…"), action: #selector(menuSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: monitor.isPaused ? L("Resume Pesty") : L("Pause Pesty"),
                     action: #selector(menuTogglePause), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("Clear History"), action: #selector(menuClear), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L("About Pesty"), action: #selector(menuAbout), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("Quit Pesty"), action: #selector(menuQuit), keyEquivalent: "q").target = self
        return menu
    }

    /// AppKit surfaces (menus, status item, window titles) are built once and do
    /// not observe `Localization`, so a language change rebuilds them by hand.
    @objc private func languageDidChange() {
        installMainMenu()
        if let item = statusItem { updateStatusItemIcon(item) }
        if let win = settingsWindow {
            win.title = L("Pesty Settings")
        }
        if let win = previewWindow, let id = previewedItemID,
           let item = store.item(withID: id) {
            win.title = L("Preview — %@", item.displayTitle)
        }
    }

    func setMenuBarIconVisible(_ visible: Bool) {
        if visible {
            setupStatusItem()
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    @objc private func menuOpen() { showBar() }
    @objc private func menuSettings() { showSettings() }
    @objc private func menuClear() { store.clearHistory() }
    @objc private func menuTogglePause() { togglePestyPause() }
    @objc private func menuQuit() { NSApp.terminate(nil) }
    @objc private func menuAbout() { showAbout() }

    func togglePestyPause() {
        monitor.togglePause()
        if let item = statusItem { updateStatusItemIcon(item) }
    }

    private func updateStatusItemIcon(_ item: NSStatusItem) {
        item.button?.image = NSImage(
            systemSymbolName: monitor.isPaused ? "pause.circle" : "doc.on.clipboard",
            accessibilityDescription: L("Pesty"))
        item.button?.image?.isTemplate = true
    }

    func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: L("Pesty"),
            .applicationVersion: Bundle.main.appVersion,
            .credits: NSAttributedString(
                string: L("A free, open-source clipboard manager for macOS.\nInspired by Paste."),
                attributes: [.font: NSFont.systemFont(ofSize: 11)])
        ])
    }

    func toggleICloudSync() {
        let enabling = !Settings.shared.iCloudSync
        if enabling && !ClipboardStore.shared.iCloudAvailable {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = L("iCloud Drive Unavailable")
            alert.informativeText = L("Sign in to iCloud and enable iCloud Drive in System Settings to sync your clipboard across your Macs.")
            alert.runModal()
            return
        }
        Settings.shared.iCloudSync = enabling
        ClipboardStore.shared.setICloudSync(enabling)
    }

    func beginBarResize(at screenPoint: NSPoint) {
        barController?.beginBarResize(at: screenPoint)
    }

    func updateBarResize(at screenPoint: NSPoint) {
        barController?.updateBarResize(at: screenPoint)
    }

    func endBarResize(at screenPoint: NSPoint) {
        barController?.endBarResize(at: screenPoint)
    }

    func cancelBarResize() {
        barController?.cancelBarResize()
    }

    func adjustBarHeight(by delta: CGFloat) {
        barController?.adjustBarHeight(by: delta)
    }

    static func restart() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", path]
        try? task.run()
        NSApp.terminate(nil)
    }

    func toggleBar() {
        if let bar = barController, bar.isPresented {
            hideBar()
        } else {
            showBar()
        }
    }

    /// A sleep cycle can strand the bar mid-transition and can drop the Carbon hotkey.
    /// Reset both rather than trying to reason about what survived.
    @objc private func systemDidWake() {
        cancelPendingHiddenLayout()
        barStateCleanWhileHidden = false
        barController?.forceHide()
        stopKeyMonitor()
        HotKeyCenter.shared.reload()
    }

    /// Docking, undocking, and resolution changes can leave the bar sized for a screen
    /// that no longer exists. Drop it so the next open re-measures.
    ///
    /// This deliberately does NOT re-register the hotkey. That notification also fires
    /// for things as minor as a colour-profile change, and a transient
    /// RegisterEventHotKey failure during display churn would leave the app with no
    /// hotkey at all until the next relaunch - the exact bug this is meant to fix.
    @objc private func screenParametersChanged() {
        cancelPendingHiddenLayout()
        barStateCleanWhileHidden = false
        barController?.forceHide()
        stopKeyMonitor()
    }

    func showBar() {
        // Match Paste's `AppCoordinator.show`: if a modal dialog is already up,
        // bring it forward instead of opening the clipboard bar underneath it.
        if NSApp.modalWindow != nil {
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        statusItemAutoHideDeadline = 0
        cancelPendingHiddenLayout()
        let front = NSWorkspace.shared.frontmostApplication
        if let front, !isPesty(front) {
            previousApp = front
            lastActiveApp = front
        }
        // A show that catches the bar on its way down only turns it round, the
        // way Paste's does: the close never landed, so the bar comes back as
        // it was instead of being put back to its opening state.
        if barController?.isHiding != true {
            let needsScrollReset = !barStateCleanWhileHidden || (barController?.isStripScrolled == true)
            resetBarState(resetScroll: needsScrollReset)
        }
        barStateCleanWhileHidden = false

        // Rebuild if the panel was ever torn down - a nil window is another way the
        // bar silently stops appearing.
        if barController == nil || barController?.window == nil {
            barController = BarWindowController()
        }
        barController?.show()
        startKeyMonitor()
    }

    /// Puts the bar back the way it opens: history, no query, the newest clip
    /// selected, the strip at its start. Guards every `@Observable` write so an
    /// already-clean bar does not trigger SwiftUI invalidations on frame 0.
    private func resetBarState(resetScroll: Bool = true) {
        // The panel keeps its first responder across orderOut, so a field
        // left focused by a hide mid-search would otherwise own the next
        // presentation's keys: Return would not paste and arrows would move
        // a caret in an empty query.
        barController?.resignSearch()
        if store.barInputMode != .cards { store.barInputMode = .cards }
        if !store.searchText.isEmpty { store.searchText = "" }
        if store.source != .history { store.source = .history }
        store.prepareForBarPresentation(resetScroll: resetScroll)
    }

    private func cancelPendingHiddenLayout() {
        pendingHiddenLayout?.cancel()
        pendingHiddenLayout = nil
    }

    /// Builds the bar and lays it out before anyone has asked for it. Building
    /// the strip takes over a tenth of a second, which used to be spent
    /// between the first hotkey press and the bar appearing.
    private func prewarmBar() {
        guard barController == nil else { return }
        barController = BarWindowController()
        barController?.layoutHidden()
    }

    /// Called once the bar is off screen. Lightweight state resets immediately,
    /// while the off-screen redraw is deferred briefly so rapid open-close cycles
    /// never stall behind a synchronous `displayIfNeeded()` right before reopen.
    func barDidHide() {
        resetBarState(resetScroll: barController?.isStripScrolled ?? true)
        barStateCleanWhileHidden = true
        cancelPendingHiddenLayout()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingHiddenLayout = nil
            self.barController?.layoutHidden()
        }
        pendingHiddenLayout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hiddenLayoutDelay, execute: work)
    }

    func hideBar() {
        stopKeyMonitor()
        // A drag that never landed must not leave its id stamped for the next
        // drop to pick up.
        ClipDragProvider.clearDraggedItem()
        barController?.hide()
    }

    func setBarSearchEditing(_ editing: Bool) {
        let mode: BarInputMode = editing ? .search : .cards
        guard store.barInputMode != mode else { return }
        store.barInputMode = mode
    }

    /// Opens the search field the way Paste does: the magnifier button expands
    /// it and hands it focus. Kept separate from `setBarSearchEditing`, which
    /// only records who owns the keystrokes and must not steal focus while the
    /// user is still arrowing through the strip.
    ///
    /// Focus is claimed on the next run-loop turn on purpose. The magnifier is
    /// a SwiftUI button, so this runs inside the mouse-down; asking for first
    /// responder now lands while the field is still at its collapsed zero
    /// width, and the editor that AppKit installs for a zero-width field
    /// resigns immediately. `controlTextDidEndEditing` then reports the search
    /// as finished and the row snaps back to the magnifier - the "flash" the
    /// click produced. Letting the expanded layout land first gives the editor
    /// a real frame to attach to.
    func beginBarSearch() {
        store.barInputMode = .search
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  store.barInputMode == .search,
                  let controller = self.barController else { return }
            // A rejected claim means the responder chain moved on in the
            // meantime; leaving the mode alone keeps the field visible rather
            // than collapsing it under the pointer.
            _ = controller.focusSearchAtEnd()
        }
    }

    /// Routes every edit from the native search field through here instead
    /// of writing `store.searchText` directly, so the selection follows the
    /// filtered results as you type instead of staying on whatever was
    /// selected before the query changed.
    func updateBarSearchText(_ text: String) {
        guard store.searchText != text else { return }
        store.searchText = text
        store.selectFirst()
    }

    func clearBarSearch() {
        let hadQuery = !store.searchText.isEmpty
        barController?.resignSearch()
        store.searchText = ""
        store.barInputMode = .cards
        if hadQuery { store.selectFirst(); searchClearedAt = Date() }
    }

    /// Collapses the field back to the magnifier without hiding the bar.
    ///
    /// The search is a transient mode over the strip, not a permanent fixture:
    /// going back to the cards, switching sources, or clicking empty space ends
    /// it. `clearBarSearch` already does the work; this only adds the "is there
    /// anything to collapse" test so a click on the panel's dead space costs
    /// nothing while no search is running.
    func collapseBarSearch() {
        guard store.barInputMode == .search || !store.searchText.isEmpty else { return }
        clearBarSearch()
    }

    /// Escape leaves the search before it leaves the bar, and collapsing the
    /// field matters as much as emptying the query: with the row still
    /// expanded there is no magnifier to click again, and the next Escape
    /// would fall through to hiding the whole panel with the field on screen.
    func cancelBarSearchOrHide() {
        if !store.searchText.isEmpty || store.barInputMode == .search {
            clearBarSearch()
        } else {
            hideBar()
        }
    }

    func pasteSelected() {
        guard let item = store.selectedItem else { return }
        pasteItem(item)
    }

    /// The app that will receive a paste after the floating Pesty panel closes.
    /// `previousApp` is captured before the panel activates, while
    /// `lastActiveApp` covers menu-bar and reopen paths where it is unavailable.
    private var pasteTarget: NSRunningApplication? {
        [lastActiveApp, previousApp, NSWorkspace.shared.frontmostApplication]
            .compactMap { $0 }
            .first { !$0.isTerminated && !isPesty($0) }
    }

    private func isPesty(_ app: NSRunningApplication) -> Bool {
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return true }
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        return app.bundleIdentifier == bundleID
    }

    func pasteItem(_ item: ClipItem, format: PasteFormat = .original) {
        let target = pasteTarget
        let wasKey = barController?.window?.isKeyWindow == true
        hideBar()
        // Release key focus immediately so synthetic ⌘V lands in `target` while
        // the bar's 0.2 s slide-out finishes (matching Paste's `NSApp.deactivate()`
        // on paste without dimming the glass on ordinary closes).
        if wasKey { NSApp.deactivate() }
        let previousChange = NSPasteboard.general.changeCount
        PasteService.paste(item, into: target, monitor: monitor, format: format)
        if Settings.shared.promoteOnPaste, NSPasteboard.general.changeCount != previousChange {
            store.promoteCopiedItem(item)
        }
    }

    #if !MAS
    /// A direct paste that quietly falls back to a copy reads as "paste is
    /// broken". Say so once per launch, in the toast rather than a modal:
    /// the clip is on the pasteboard and Command-V finishes the job.
    func noteBlockedDirectPaste() {
        guard !notedBlockedDirectPaste else { return }
        notedBlockedDirectPaste = true
        copyToast.show(message: L("Copied. Grant Accessibility in System Settings to paste directly."),
                       symbol: "exclamationmark.triangle.fill",
                       linger: 4)
    }
    #endif

    func copyItem(_ item: ClipItem) {
        let previousChange = NSPasteboard.general.changeCount
        let change = PasteService.copy(item)
        monitor.suppressUntilChangeCount = change
        // PasteService.copy leaves the pasteboard alone when an image file is
        // missing; neither the promotion nor the toast should claim otherwise.
        if change != previousChange {
            store.promoteCopiedItem(item)
            copyToast.show()
        }
        // Tink, not Pop: copy and paste stay audibly distinct.
        if Settings.shared.playSoundOnCopy { NSSound(named: "Tink")?.play() }
        hideBar()
    }

    func copySelected() {
        guard let item = store.selectedItem else { return }
        copyItem(item)
    }

    var pasteMenuTitle: String {
        guard let name = pasteTarget?.localizedName,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return L("Paste")
        }
        return L("Paste to %@", name)
    }

    func editItem(_ item: ClipItem, launchWritingTools: Bool = false) {
        suppressAutoHide = true
        defer { suppressAutoHide = false }

        guard let edit = ClipEditor.run(for: item, launchWritingTools: launchWritingTools) else { return }

        let changed: Bool
        switch edit {
        case let .text(text, richTextData):
            changed = store.updateTextContent(text, richTextData: richTextData, for: item)
        case let .color(hex):
            changed = store.updateColorContent(hex, for: item)
        }
        guard changed, let updated = store.item(withID: item.id) else { return }
        if previewedItemID == item.id { showPreview(for: updated) }
    }

    func showPreview(for item: ClipItem) {
        suppressAutoHide = true
        defer { suppressAutoHide = false }
        NSApp.activate(ignoringOtherApps: true)

        let host = NSHostingController(rootView: ClipPreviewView(item: item))
        let title = L("Preview — %@", item.displayTitle)
        previewedItemID = item.id

        if let window = previewWindow {
            window.title = title
            window.contentViewController = host
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 540, height: 400))
        window.minSize = NSSize(width: 400, height: 260)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        previewWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    func showSharePicker(for item: ClipItem) {
        let items = shareItems(for: item)
        guard !items.isEmpty,
              let view = barController?.window?.contentView ?? NSApp.keyWindow?.contentView else { return }
        suppressAutoHide = true
        defer { suppressAutoHide = false }
        let picker = NSSharingServicePicker(items: items)
        let anchor = NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        picker.show(relativeTo: anchor, of: view, preferredEdge: .maxY)
    }

    private func shareItems(for item: ClipItem) -> [Any] {
        switch item.type {
        case .image:
            return store.loadImage(for: item).map { [$0] } ?? []
        case .file:
            let urls = item.fileURLs.compactMap(URL.init(string:)).filter(\.isFileURL)
            return urls.isEmpty ? (store.fullText(for: item).map { [$0 as NSString] } ?? []) : urls
        case .color, .text, .richText, .link:
            return store.fullText(for: item).map { [$0 as NSString] } ?? []
        }
    }

    /// `permanently` skips Undo for this one deletion: the user held Option.
    func deleteEffectiveSelection(permanently: Bool = false) {
        let container = store.source
        let selection = store.effectiveSelectionIDs
        let targets = store.visibleItems.filter { selection.contains($0.id) }
        guard !targets.isEmpty else { return }
        if targets.count == 1 {
            store.delete(items: targets, from: container, permanently: permanently)
            return
        }
        suppressAutoHide = true
        defer { suppressAutoHide = false }
        NSApp.activate(ignoringOtherApps: true)
        let noUndo = permanently || Settings.shared.deletePermanently
        let preservesPinnedInHistory = container == .history && targets.contains(where: \.isPinned)
        let preservesHistoryFromPinboard: Bool = {
            if case .pinboard = container { return targets.contains(where: \.inHistory) }
            return false
        }()
        let alert = Self.makeBulkDeleteAlert(
            count: targets.count,
            noUndo: noUndo,
            preservesPinnedInHistory: preservesPinnedInHistory,
            preservesHistoryFromPinboard: preservesHistoryFromPinboard
        )
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.delete(items: targets, from: container, permanently: permanently)
    }

    /// Builds the multi-clip deletion confirmation alert.
    ///
    /// Matches Paste's multi-select delete alert (`isDestructive = false`):
    /// setting `hasDestructiveAction = true` causes AppKit's `NSAlert.layout()`
    /// to clear the first button's `"\r"` key equivalent, preventing Return
    /// from confirming the dialog. Keeping it as the default button lets Return
    /// confirm and Escape cancel.
    static func makeBulkDeleteAlert(count: Int,
                                    noUndo: Bool,
                                    preservesPinnedInHistory: Bool = false,
                                    preservesHistoryFromPinboard: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L("Delete %ld Clips?", count)
        #if MAS
        var info = noUndo
            ? L("This cannot be undone. When iCloud sync is on, these clips are also removed from your other devices.")
            : L("You can undo this with ⌘Z for the next 5 minutes. When iCloud sync is on, these clips are also removed from your other devices.")
        #else
        var info = noUndo
            ? L("This cannot be undone.")
            : L("You can undo this with ⌘Z for the next 5 minutes.")
        #endif
        if preservesPinnedInHistory {
            info += " " + L("Pinned clips stay on their pinboards.")
        } else if preservesHistoryFromPinboard {
            info += " " + L("Clips still in history remain in Clipboard History.")
        }
        alert.informativeText = info
        alert.addButton(withTitle: L("Delete %ld Clips", count))
        alert.addButton(withTitle: L("Cancel"))
        return alert
    }

    func deleteSelection(containing item: ClipItem) {
        if store.multiSelectedIDs.contains(item.id) {
            deleteEffectiveSelection()
        } else {
            store.delete(item)
        }
    }

    func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            return
        }
        let view = SettingsView()
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = L("Pesty Settings")
        win.styleMask = [.titled, .closable, .miniaturizable]
        // Let the title strip share the window background instead of drawing
        // its own lighter material, so the whole window reads as one surface.
        win.titlebarAppearsTransparent = true
        win.setContentSize(NSSize(width: 520, height: 560))
        win.center()
        win.isReleasedWhenClosed = false
        settingsWindow = win
        win.makeKeyAndOrderFront(nil)
    }

    /// Edit ▸ Select All. A text view keeps the keystroke; otherwise, while the
    /// bar is key, it selects every visible clip.
    @objc func menuSelectAll(_ sender: Any?) {
        if let text = NSApp.keyWindow?.firstResponder as? NSText {
            text.selectAll(sender)
            return
        }
        guard barController?.window?.isKeyWindow == true,
              barController?.searchOwnsFirstResponder != true else { return }
        store.selectAllVisible()
        BarClickRouter.log("select-all visible=\(store.visibleItems.count) multi=\(store.multiSelectedIDs.count)")
    }

    /// Handles commands that only apply while the Paste Bar owns keyboard focus.
    /// The panel's key-equivalent path calls this before SwiftUI receives command keys.
    func handleBarCommandShortcut(_ event: NSEvent) -> Bool {
        guard barController?.window?.isKeyWindow == true else { return false }

        let flags = event.modifierFlags
        guard flags.contains(.command), flags.contains(.shift),
              !flags.contains(.control), !flags.contains(.option) else { return false }

        switch Int(event.keyCode) {
        case kVK_ANSI_S:
            showSettings()
            return true
        case kVK_ANSI_P:
            togglePestyPause()
            return true
        default:
            return false
        }
    }

    private func startKeyMonitor() {
        stopKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event)
        }
    }

    private func stopKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        // Events belonging to a native context menu, editor, alert, or the
        // Settings window must stay with their own responder chain. The bar
        // monitor is only responsible for keys delivered to the panel itself.
        guard NSApp.modalWindow == nil,
              let barWindow = barController?.window,
              event.window === barWindow else { return event }

        // Only while the handle is being dragged: it takes first responder as
        // soon as it is laid out, so keying on the type alone sent every
        // Escape, Return, and arrow key to a view that ignores them, which is
        // why the bar had no keyboard control at all.
        if let handle = barWindow.firstResponder as? BarResizeHandleResponder,
           handle.isResizing {
            return event
        }

        if handleBarCommandShortcut(event) { return nil }

        let code = Int(event.keyCode)
        let flags = event.modifierFlags
        let cmd = flags.contains(.command)
        let ctrl = flags.contains(.control)
        let opt = flags.contains(.option)

        if let digit = Self.quickPasteDigit(for: code),
           includes(Settings.shared.quickPasteModifier, in: flags) {
            let items = store.visibleItems
            if digit <= items.count {
                let plain = includes(Settings.shared.plainTextModifier, in: flags)
                    && Settings.shared.plainTextModifier != Settings.shared.quickPasteModifier
                pasteItem(items[digit - 1], format: plain ? .plainText : .original)
            }
            return nil
        }

        // Past the quick-paste digits, the native search field owns the event
        // while it is editing: selection, clipboard commands, deletion, spaces,
        // keyboard layouts, and composed text all need real AppKit
        // text-editing behavior. Return and the arrows come back through the
        // field's delegate.
        if barController?.searchOwnsFirstResponder == true {
            return event
        }

        switch code {
        case kVK_Escape:
            if !store.multiSelectedIDs.isEmpty {
                store.clearMultiSelection()
            } else if !store.searchText.isEmpty {
                store.searchText = ""; store.selectFirst()
                searchClearedAt = Date()
            } else { hideBar() }
            return nil
        case kVK_Return, kVK_ANSI_KeypadEnter:
            pasteSelected(); return nil
        case kVK_LeftArrow:
            if cmd { moveBarSection(by: -1) } else { store.moveSelection(by: -1) }
            return nil
        case kVK_RightArrow:
            if cmd { moveBarSection(by: 1) } else { store.moveSelection(by: 1) }
            return nil
        case kVK_UpArrow:
            store.moveSelection(by: -1); return nil
        case kVK_DownArrow:
            store.moveSelection(by: 1); return nil
        case kVK_Delete:
            if cmd { deleteEffectiveSelection(permanently: opt); return nil }
            // Backspace edits the query before it can remove a filtered clip,
            // even when focus has already moved back to the cards (e.g.
            // after Return submitted the search). Refocusing the native
            // field and returning the same event lets it handle the
            // backspace itself, rather than manually mutating the string.
            if !store.searchText.isEmpty {
                store.barInputMode = .search
                if barController?.focusSearchAtEnd() == true {
                    return event
                }
                store.searchText.removeLast(); store.selectFirst()
                if store.searchText.isEmpty { searchClearedAt = Date() }
                return nil
            }
            // A bare Backspace deletes the selected clip, but only as a
            // deliberate, separate keypress. Auto-repeat is ignored - a held
            // Backspace that just finished clearing a query must not start
            // deleting clips at the key-repeat rate - and a short cooldown
            // after the search empties separates "clear the query" from
            // "delete a clip". Command-Z brings a deleted clip back for five
            // minutes unless Option was held, and deletions replicate to
            // other devices when sync is on.
            if !event.isARepeat,
               Date().timeIntervalSince(searchClearedAt) > Self.deleteAfterSearchClearCooldown {
                deleteEffectiveSelection(permanently: opt)
            }
            return nil
        case kVK_ForwardDelete:
            deleteEffectiveSelection(permanently: opt)
            return nil
        case kVK_ANSI_A:
            if cmd, !ctrl, !opt, !flags.contains(.shift) {
                store.selectAllVisible()
                BarClickRouter.log("select-all visible=\(store.visibleItems.count) multi=\(store.multiSelectedIDs.count)")
                return nil
            }
        case kVK_ANSI_Z:
            if cmd, !ctrl, !opt, !flags.contains(.shift), store.undoLastDelete() { return nil }
        case kVK_ANSI_C:
            if cmd, !ctrl, !opt, !flags.contains(.shift) { copySelected(); return nil }
        default:
            break
        }

        if isPrintableTextIntent(event) {
            store.barInputMode = .search
            if barController?.focusSearchAtEnd() == true {
                // The local monitor runs before responder dispatch. Returning
                // the same event now sends its very first character directly
                // to the newly focused native field editor — no character is
                // lost transferring focus mid-keystroke.
                return event
            }
            if let chars = fallbackSearchCharacters(from: event) {
                store.searchText.append(chars)
                store.selectFirst()
            }
            return nil
        }
        return event
    }

    /// Cycles the same sources, in the same order, that the tab bar presents.
    /// The plus button is intentionally excluded: it creates a new pinboard
    /// rather than representing a navigable section.
    private func moveBarSection(by delta: Int) {
        let sources: [BarSource] = [.history] + store.pinboards.map { .pinboard($0.id) }
        guard !sources.isEmpty else { return }

        let currentIndex = sources.firstIndex(of: store.source) ?? 0
        let nextIndex = (currentIndex + delta % sources.count + sources.count) % sources.count
        store.source = sources[nextIndex]
        store.selectFirst()
    }

    private func isPrintableTextIntent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        guard !flags.contains(.command),
              !flags.contains(.control),
              let chars = event.charactersIgnoringModifiers,
              !chars.isEmpty else { return false }
        return chars.unicodeScalars.contains {
            $0.value >= 0x20
                && $0.value != 0x7F
                && !(0xF700...0xF8FF).contains($0.value)
        }
    }

    private func fallbackSearchCharacters(from event: NSEvent) -> String? {
        let flags = event.modifierFlags
        guard !flags.contains(.command),
              !flags.contains(.control),
              let chars = event.characters,
              !chars.isEmpty,
              chars.unicodeScalars.allSatisfy({
                  $0.value >= 0x20
                      && $0.value != 0x7F
                      && !(0xF700...0xF8FF).contains($0.value)
              }) else { return nil }
        return chars
    }

    private static func quickPasteDigit(for keyCode: Int) -> Int? {
        switch keyCode {
        case kVK_ANSI_1, kVK_ANSI_Keypad1: return 1
        case kVK_ANSI_2, kVK_ANSI_Keypad2: return 2
        case kVK_ANSI_3, kVK_ANSI_Keypad3: return 3
        case kVK_ANSI_4, kVK_ANSI_Keypad4: return 4
        case kVK_ANSI_5, kVK_ANSI_Keypad5: return 5
        case kVK_ANSI_6, kVK_ANSI_Keypad6: return 6
        case kVK_ANSI_7, kVK_ANSI_Keypad7: return 7
        case kVK_ANSI_8, kVK_ANSI_Keypad8: return 8
        case kVK_ANSI_9, kVK_ANSI_Keypad9: return 9
        default: return nil
        }
    }

    private func includes(_ carbonModifier: Int, in flags: NSEvent.ModifierFlags) -> Bool {
        switch carbonModifier {
        case cmdKey: return flags.contains(.command)
        case optionKey: return flags.contains(.option)
        case controlKey: return flags.contains(.control)
        case shiftKey: return flags.contains(.shift)
        default: return false
        }
    }
}

extension Bundle {
    var appVersion: String {
        let short = infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }
}
