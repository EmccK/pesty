import AppKit
import ImageIO
import SwiftUI

struct ClipCardView: View {
    let item: ClipItem
    /// Square side in points, handed down by the strip so every card grows and
    /// shrinks with the bar the same way Paste's do.
    let side: CGFloat
    let isHistory: Bool
    let boardColorHex: String?
    let quickPasteNumber: String?

    @State private var preview: NSImage?
    @State private var previewFailed = false
    @State private var fileInfo: ClipPreviewProvider.FileInfo?
    @State private var loadedPixelSize: CGSize?
    /// Populated only for an unseen app bundle ID whose icon was not yet warmed.
    /// Warmed icons resolve synchronously from `AppIconProvider` on frame 1
    /// without mutating `@State` or triggering a second render pass.
    @State private var asyncBandStyle: AppIconProvider.BandStyle?

    private var bandHeight: CGFloat {
        max(Theme.bandMinHeight, side * Theme.bandHeightRatio)
    }

    private var resolvedBandStyle: AppIconProvider.BandStyle {
        if let cached = AppIconProvider.cachedBandStyle(
            forBundleID: item.sourceBundleID,
            boardColorHex: boardColorHex
        ) {
            return cached
        }
        return asyncBandStyle ?? AppIconProvider.neutralBandStyle
    }

    private var needsMediaLoader: Bool {
        item.type == .image || item.type == .file
    }

    /// The card's own face: band, content, rounded corners. Shared by `body` and
    /// by the drag preview so a change to the surface cannot land in one and
    /// miss the other. Everything that belongs to the *view* rather than the
    /// card - the selection ring, the shadow, the hover stroke - is drawn
    /// behind it by `CardBackdrop`.
    private var cardSurface: some View {
        VStack(spacing: 0) {
            band
            contentArea
        }
        .frame(width: side, height: side)
        .background(Theme.cardBody)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous))
    }

    var body: some View {
        cardSurface
            .contentShape(Rectangle())
            // Clicks are routed by `BarPanel.sendEvent` — see `BarClickRouter`.
            .onDrag {
                ClipDragProvider.make(for: item)
            } preview: {
                // The drag image is the card's own surface, not the view.
                // Snapshotting the view took everything stacked *behind* it along:
                // the 4 pt selection ring, whose corner radius is
                // `cardCorner + selectedCardRing` and therefore not concentric with
                // the card's, plus the hover stroke and the shadow.
                cardSurface
            }
            .contextMenu { ClipCardContextMenu(item: item) }
            .background {
                if needsMediaLoader {
                    Color.clear
                        .task(id: item.id) { await loadPreview() }
                }
            }
            .onAppear { ensureBandStyleLoaded() }
            .onChange(of: item.sourceBundleID) { _, _ in
                asyncBandStyle = nil
                ensureBandStyleLoaded()
            }
    }

    private func ensureBandStyleLoaded() {
        guard boardColorHex == nil,
              let bundleID = item.sourceBundleID,
              AppIconProvider.cachedBandStyle(forBundleID: bundleID, boardColorHex: nil) == nil else {
            return
        }
        AppIconProvider.resolveAsync(forBundleID: bundleID) { style in
            if asyncBandStyle != style {
                asyncBandStyle = style
            }
        }
    }

    /// The colored header band: the clip's type and when it was copied on the
    /// left, the source app's own icon filling the band's right end and clipped
    /// by the card's corner, exactly as Paste draws it.
    ///
    /// A pinboard keeps only the title. The age belongs to history - a log is
    /// read by when - and the icon goes with it: a pinned clip belongs to the
    /// board rather than to the app it happened to be copied from.
    private var band: some View {
        let style = resolvedBandStyle
        let primaryText = style.needsDarkText ? Theme.bandTextOnLight : Theme.bandTextPrimary
        let secondaryText = style.needsDarkText ? Theme.bandTextSecondaryOnLight : Theme.bandTextSecondary
        return ZStack(alignment: .topLeading) {
            style.color
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(bandTitle)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(primaryText)
                    if isHistory {
                        ClipAgeLabel(createdAt: item.createdAt, color: secondaryText)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.leading, Theme.cardOverlayInset)
            // The icon owns the band's right end, so the labels stop short of it.
            .padding(.trailing, showsSourceIcon ? bandHeight + 6 : Theme.cardOverlayInset)
            // Centred rather than hung from a fixed top padding. A pinboard card
            // carries one line in a band sized for two, so top-aligning it left
            // most of the band empty; centring also keeps the block in the
            // middle at every bar height the user drags to, instead of drifting
            // toward the top as the band grows.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

            if showsSourceIcon {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Image(nsImage: AppIconProvider.cachedIcon(forBundleID: item.sourceBundleID) ?? AppIconProvider.generic)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: bandHeight, height: bandHeight)
                }
            }
        }
        .frame(height: bandHeight)
        .clipped()
    }

    /// A renamed clip is identified by its name; otherwise the band says what
    /// the clip *is*. This is the only place a rename shows up on a text card -
    /// its body is the text itself - so the band has to honour it.
    private var bandTitle: String {
        if let title = item.customTitle,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        return cardTypeLabel
    }

    /// Whether the band ends with the source app's icon.
    ///
    /// A pinned clip keeps its board's band everywhere - that is what makes the
    /// same clip look the same in history and on its board - but the source
    /// icon belongs to the log. Paste drops it from a pinned card in history
    /// too, leaving the age as the only thing history adds.
    private var showsSourceIcon: Bool {
        isHistory && !item.isPinned
    }

    private var cardTypeLabel: String {
        if item.type == .file, item.fileURLs.count > 1 {
            return L("%ld files", item.fileURLs.count)
        }
        return item.type.label
    }

    /// Everything below the band: the preview fills it, and the metadata line
    /// sits centered along the card's bottom edge.
    private var contentArea: some View {
        ZStack(alignment: .bottom) {
            content
            footer
                .padding(.horizontal, Theme.cardOverlayInset)
                .padding(.bottom, 10)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.cardBody)
        .clipped()
    }

    /// Image clips, and file clips pointing at an image, which is how a copied
    /// screenshot usually arrives, run edge to edge instead of sitting inset.
    private var showsImage: Bool {
        ClipPreviewProvider.showsImage(item) && !previewFailed
    }

    @ViewBuilder
    private var content: some View {
        switch item.type {
        case .image:
            imageCanvas
        case .color:
            ZStack {
                Rectangle().fill(Color(hex: item.colorHex ?? "#000") ?? .black)
                Text(item.colorHex ?? "")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white).shadow(radius: 1)
            }
        case .file:
            if showsImage {
                imageCanvas
            } else {
                fileContent
            }
        case .link:
            VStack(spacing: 10) {
                Spacer(minLength: 0)
                Image(systemName: "safari").font(.system(size: 34, weight: .light))
                    .foregroundStyle(Theme.cardTextSecondary)
                Text(item.displayTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.cardTextPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
        default:
            // The floating header reserves the top of the card, the metadata
            // the bottom; the text lives between them.
            Text(item.cachedPreviewText)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.cardTextPrimary)
                .lineLimit(10)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 13)
                .padding(.top, Theme.cardContentTopInset)
                .padding(.bottom, Theme.cardContentBottomInset)
        }
    }

    /// Over a checkerboard, so a transparent cut-out is distinguishable from
    /// an image on the card surface.
    private var imageCanvas: some View {
        ZStack {
            CheckerboardBackground()
            if let image = preview ?? ClipPreviewProvider.cachedImage(for: item) {
                Image(nsImage: image)
                    .resizable().interpolation(.medium).scaledToFit()
            } else {
                placeholder("photo")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    @ViewBuilder
    private var fileContent: some View {
        VStack(spacing: 9) {
            Spacer(minLength: 0)
            if let icon = fileInfo?.icon ?? ClipPreviewProvider.cachedIcon(for: item) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: Theme.fileIconSize, height: Theme.fileIconSize)
                    .opacity(fileInfo?.isMissing == true ? 0.5 : 1)
            } else {
                Image(systemName: "doc.fill").font(.system(size: 32))
                    .foregroundStyle(Theme.cardTextTertiary)
            }
            Text(item.displayTitle).font(.system(size: 12))
                .foregroundStyle(Theme.cardTextSecondary).lineLimit(2)
                .multilineTextAlignment(.center)
            if fileInfo?.isMissing == true {
                Text(L("File not found"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.cardTextTertiary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 13)
        .padding(.top, Theme.cardContentTopInset)
        .padding(.bottom, Theme.cardContentBottomInset)
    }

    private func loadPreview() async {
        // Avoid writing `@State` when the cache already holds the image or icon
        // read synchronously by `body`: mutating `@State` with an already-cached
        // value would force an unnecessary second render pass while scrolling.
        if previewFailed { previewFailed = false }

        if ClipPreviewProvider.showsImage(item) {
            let cached = ClipPreviewProvider.cachedImage(for: item)
            if cached == nil {
                let scale = NSScreen.main?.backingScaleFactor ?? 2
                let loaded = await ClipPreviewProvider.image(for: item, scale: scale)
                guard !Task.isCancelled else { return }
                if let loaded {
                    preview = loaded
                } else if item.type == .file {
                    previewFailed = true
                }
            }
            // Populate pixel dimensions off the main actor when not already cached
            // (for example, an image file decoded via QuickLookThumbnailing).
            if let url = imageMetadataURL, ImagePixelSize.cached(for: url) == nil {
                let size = await Task.detached(priority: .utility) {
                    ImagePixelSize.of(url)
                }.value
                guard !Task.isCancelled else { return }
                if let size, loadedPixelSize != size {
                    loadedPixelSize = size
                }
            } else if let url = imageMetadataURL, let cachedSize = ImagePixelSize.cached(for: url),
                      loadedPixelSize == nil {
                // Already cached during thumbnail decode — refresh the footer if it
                // rendered before the decode completed.
                if cached == nil { loadedPixelSize = cachedSize }
            }
            if !previewFailed { return }
        }

        guard item.type == .file else { return }
        let cachedInfo = ClipPreviewProvider.cachedFileInfo(for: item)
        let resolved = await ClipPreviewProvider.fileInfo(for: item)
        guard !Task.isCancelled else { return }
        if let resolved,
           cachedInfo == nil || resolved.isMissing != cachedInfo?.isMissing {
            fileInfo = resolved
        }
    }

    private var imageMetadataURL: URL? {
        if item.type == .image { return ClipboardStore.shared.imageURL(for: item) }
        return ClipPreviewProvider.imageFileURL(for: item)
    }

    private func placeholder(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 30))
            .foregroundStyle(Theme.cardTextTertiary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        ZStack {
            metaLine
                .frame(maxWidth: .infinity)
            if let quickPasteNumber {
                QuickPasteHint(id: item.id, number: quickPasteNumber)
            }
        }
    }

    /// The metadata line gets a shadow only where it sits on a picture or a
    /// color swatch. On a plain card the shadow is all but the card's own
    /// color and cannot be seen, while a shadow cast by text is one the
    /// compositor has to work out again on every frame the card is on screen.
    @ViewBuilder
    private var metaLine: some View {
        let line = Text(metaLeft)
            .font(.system(size: 11))
            .foregroundStyle(Theme.cardTextSecondary)
            .lineLimit(1)
            .truncationMode(.middle)
        if item.type == .color || showsImage {
            line.shadow(color: Theme.overlayTextShadow, radius: 2, y: 1)
        } else {
            line
        }
    }

    /// NSHomeDirectory is the sandbox container in the App Store build, so the
    /// real home comes from the account record instead.
    private static let homePath: String = {
        if let home = getpwuid(getuid())?.pointee.pw_dir { return String(cString: home) }
        return NSHomeDirectory()
    }()

    private static func abbreviatedPath(_ path: String) -> String {
        if path == homePath { return "~" }
        guard path.hasPrefix(homePath + "/") else { return path }
        return "~" + path.dropFirst(homePath.count)
    }

    /// The footer line is read without touching disk on the main thread.
    /// Image dimensions come strictly from the in-memory `ImagePixelSize` cache
    /// (populated off-main during capture and thumbnail decode).
    private var metaLeft: String {
        switch item.type {
        case .image:
            if let size = loadedPixelSize ?? ImagePixelSize.cached(for: item) {
                return "\(Int(size.width)) × \(Int(size.height))"
            }
            return L("Image")
        case .file:
            if let imageURL = ClipPreviewProvider.imageFileURL(for: item) {
                if let size = loadedPixelSize ?? ImagePixelSize.cached(for: imageURL) {
                    return "\(Int(size.width)) × \(Int(size.height))"
                }
                return imageURL.lastPathComponent
            }
            return ClipCardMetaCache.value(for: item) { computeCachedMetaLeft() }
        default:
            return ClipCardMetaCache.value(for: item) { computeCachedMetaLeft() }
        }
    }

    private func computeCachedMetaLeft() -> String {
        switch item.type {
        case .text, .richText:
            return L("%ld characters", item.charCount)
        case .link:
            return (item.text ?? item.textPrefix ?? "").replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
        case .file:
            guard item.fileURLs.count == 1,
                  let url = item.fileURLs.first.flatMap(URL.init(string:)) else {
                return item.fileURLs
                    .compactMap { URL(string: $0)?.lastPathComponent }
                    .joined(separator: ", ")
            }
            return Self.abbreviatedPath(url.path)
        case .image:
            return L("Image")
        case .color:
            return item.colorHex ?? L("Color")
        }
    }
}

/// Isolated context menu view so reading `store.multiSelectedIDs`,
/// `store.pinboards`, and `FormatConverter.canConvert` never registers
/// observation dependencies on `ClipCardView` itself.
private struct ClipCardContextMenu: View {
    let item: ClipItem
    private var store: ClipboardStore { ClipboardStore.shared }

    private static let writingToolsSupported: Bool = {
        guard #available(macOS 15.2, *) else { return false }
        return NSWritingToolsCoordinator.isWritingToolsAvailable
    }()

    var body: some View {
        let canConvert = FormatConverter.canConvert(item)

        Button { AppController.shared.pasteItem(item) } label: {
            Label(AppController.shared.pasteMenuTitle, systemImage: "doc.on.clipboard")
        }

        Button { AppController.shared.pasteItem(item, format: .plainText) } label: {
            Label(L("Paste as Plain Text"), systemImage: "text.alignleft")
        }
        .disabled(item.plainText == nil)

        Button { AppController.shared.pasteItem(item, format: .cleanFormatting) } label: {
            Label(L("Paste with Clean Formatting"), systemImage: "paintbrush")
        }
        .disabled(!canConvert)

        Button { AppController.shared.pasteItem(item, format: .markdown) } label: {
            Label(L("Paste as Markdown"), systemImage: "number")
        }
        .disabled(!canConvert)

        Button { AppController.shared.copyItem(item) } label: {
            Label(L("Copy"), systemImage: "doc.on.doc")
        }

        Divider()

        Button { AppController.shared.editItem(item) } label: {
            Label(L("Edit"), systemImage: "pencil")
        }
        .disabled(!isEditable)

        if Self.writingToolsSupported && [.text, .richText, .link].contains(item.type) {
            Button { AppController.shared.editItem(item, launchWritingTools: true) } label: {
                Label(L("Writing Tools"), systemImage: "pencil.and.scribble")
            }
        }

        Button { renameItem() } label: {
            Label(L("Rename…"), systemImage: "pencil.line")
        }

        Divider()

        Menu {
            if store.pinboards.isEmpty {
                Button(L("No Pinboards Yet")) {}
                    .disabled(true)
            } else {
                ForEach(store.pinboards) { b in
                    Button { store.saveToPinboard(item, boardID: b.id) } label: {
                        Label {
                            Text(b.name)
                        } icon: {
                            Image(nsImage: PinboardSwatch.dot(hex: b.colorHex))
                                .renderingMode(.original)
                        }
                    }
                }
            }
            Divider()
            Button { pinToNewBoard() } label: {
                Label(L("Create Pinboard…"), systemImage: "plus")
            }
        } label: {
            Label(L("Pin"), systemImage: "pin")
        }

        // Paste's `remove_item_from_pinboard`: the clip goes back to being
        // history-only, and because history and boards share one record it is
        // still there afterwards. Only offered where it means something.
        if item.isPinned {
            Button { store.removeFromPinboard(item) } label: {
                Label(L("Unpin"), systemImage: "pin.slash")
            }
        }

        Divider()

        Button { AppController.shared.showPreview(for: item) } label: {
            Label(L("Preview"), systemImage: "eye")
        }

        Button { AppController.shared.showSharePicker(for: item) } label: {
            Label(L("Share"), systemImage: "square.and.arrow.up")
        }

        Divider()

        Button(role: .destructive) {
            AppController.shared.deleteSelection(containing: item)
        } label: {
            Label(deleteMenuTitle, systemImage: "trash")
        }
    }

    private var deleteMenuTitle: String {
        let count = store.multiSelectedIDs.contains(item.id) ? store.multiSelectedIDs.count : 1
        return count > 1 ? L("Delete %ld Clips", count) : L("Delete")
    }

    private var isEditable: Bool {
        [.text, .richText, .link, .color].contains(item.type)
    }

    private func renameItem() {
        if let title = TextPrompt.run(title: L("Rename"), message: L("Card title"),
                                      defaultValue: item.customTitle ?? "") {
            store.setTitle(title, for: item)
        }
    }

    private func pinToNewBoard() {
        if let name = TextPrompt.run(title: L("Create Pinboard"), message: L("Name")) {
            let board = store.addPinboard(name: name)
            store.saveToPinboard(item, boardID: board.id)
        }
    }
}

/// A clip's age as of the moment the bar was opened.
///
/// Its own view, so that opening the bar re-words this one line. Reading the
/// date in the card's body would re-evaluate every card on screen instead, on
/// the hotkey path.
private struct ClipAgeLabel: View {
    let createdAt: Date
    let color: Color

    var body: some View {
        Text(ClipItem.relativeDate(for: createdAt, now: ClipboardStore.shared.presentationDate))
            .font(.system(size: 11))
            .foregroundStyle(color)
    }
}

/// Paste keeps cards clean, so the quick-paste number only shows while the
/// pointer is over the card. Subscribes to a per-id hover flag so moving the
/// pointer only invalidates the cards whose hover state actually flipped.
private struct QuickPasteHint: View {
    let id: UUID
    let number: String

    var body: some View {
        let shown = BarHover.shared.flag(for: id).isHovered
        HStack(spacing: 3) {
            Spacer(minLength: 0)
            Text(Settings.shared.quickPasteModifierDisplay)
                .font(.system(size: 10, weight: .semibold))
            Text(number)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(Theme.cardTextTertiary)
        .opacity(shown ? 1 : 0)
        .animation(.easeOut(duration: 0.1), value: shown)
    }
}

/// The standard transparency checkerboard drawn behind image clips, rendered
/// from a tiny cached 16×16 pt tiled bitmap per appearance instead of a
/// per-card Metal `.drawingGroup()` Canvas with hundreds of Path fills.
private struct CheckerboardBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(nsImage: CheckerboardTileCache.tile(isDark: colorScheme == .dark))
            .resizable(resizingMode: .tile)
    }
}

@MainActor
private enum CheckerboardTileCache {
    private static let darkTile = makeTile(
        base: NSColor(white: 0.0667, alpha: 1),
        alt: NSColor(white: 0.0941, alpha: 1)
    )
    private static let lightTile = makeTile(
        base: NSColor.white,
        alt: NSColor(white: 0.87, alpha: 1)
    )

    static func tile(isDark: Bool) -> NSImage {
        isDark ? darkTile : lightTile
    }

    private static func makeTile(base: NSColor, alt: NSColor) -> NSImage {
        let square = 16 // 8 pt @ 2x Retina
        let side = square * 2
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        ctx.setFillColor(base.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.setFillColor(alt.cgColor)
        ctx.fill([
            CGRect(x: 0, y: 0, width: square, height: square),
            CGRect(x: square, y: square, width: square, height: square),
        ])
        guard let cgImage = ctx.makeImage() else {
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: 16, height: 16))
    }
}

/// Footer text per clip, keyed by the clip's identity and the fields it reads.
/// A rename or a re-copy stamps a new `createdAt`, which is folded into the
/// token so a promoted clip does not keep the previous line.
@MainActor
enum ClipCardMetaCache {
    private struct Entry {
        let token: String
        let text: String
    }

    @MainActor private static var storage: [UUID: Entry] = [:]
    private static let limit = 1_024

    static func value(for item: ClipItem, compute: () -> String) -> String {
        let lang = Localization.shared.resolvedCode
        let token = "\(lang)|\(item.contentHash)|\(item.createdAt.timeIntervalSinceReferenceDate)|\(item.imageFileName ?? "")|\(item.customTitle ?? "")|\(item.charCount)"
        if let entry = storage[item.id], entry.token == token { return entry.text }
        if storage.count >= limit { storage.removeAll(keepingCapacity: true) }
        let text = compute()
        storage[item.id] = Entry(token: token, text: text)
        return text
    }
}

/// Reads an image clip's pixel dimensions from the file's metadata instead of
/// decoding it, and remembers them in an in-memory cache. Card bodies only
/// read `cached(for:)` so they never stall the main thread on disk I/O.
@MainActor
enum ImagePixelSize {
    /// Guarded by the lock rather than the main actor: reads and writes happen
    /// on background decode queues as well as main-actor cache probes.
    nonisolated(unsafe) private static var cache: [String: CGSize?] = [:]
    nonisolated private static let cacheLimit = 512
    nonisolated private static let lock = NSLock()

    static func cached(for item: ClipItem) -> CGSize? {
        guard item.imageFileName != nil,
              let url = ClipboardStore.shared.imageURL(for: item) else { return nil }
        return cached(for: url)
    }

    nonisolated static func cached(for url: URL) -> CGSize? {
        lock.lock()
        let entry = cache[url.path]
        lock.unlock()
        return entry ?? nil
    }

    nonisolated static func store(_ size: CGSize?, for url: URL) {
        let key = url.path
        lock.lock()
        if cache.count >= cacheLimit { cache.removeAll(keepingCapacity: true) }
        cache.updateValue(size, forKey: key)
        lock.unlock()
    }

    nonisolated static func read(from source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: width, height: height)
    }

    static func of(_ item: ClipItem) -> CGSize? {
        guard item.imageFileName != nil,
              let url = ClipboardStore.shared.imageURL(for: item) else { return nil }
        return of(url)
    }

    /// Nonisolated so the header read runs off the main actor: a missing or
    /// network-backed file used to stall the strip for a full main-thread turn
    /// the first time a card appeared.
    nonisolated static func of(_ url: URL) -> CGSize? {
        let name = url.path
        lock.lock()
        if let cached = cache[name] { lock.unlock(); return cached }
        lock.unlock()
        let size = read(url)
        store(size, for: url)
        return size
    }

    nonisolated private static func read(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return read(from: source)
    }
}
