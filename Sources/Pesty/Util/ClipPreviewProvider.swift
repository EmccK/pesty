import AppKit
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Cards are at most `Theme.cardMaxSide` (320 pt) square, so 640 px matches
/// 2x Retina 1:1 even at maximum bar height while cutting decode time and cache
/// memory by ~60% compared to 1024 px.
private let maxPreviewPixels = 640

/// What a card would otherwise read from disk on every render: the picture for
/// image clips and image files, and the Finder icon for other file clips.
/// Lookups are synchronous and never touch disk; loading runs off the main
/// actor and fills caches bounded by count and byte cost.
@MainActor
enum ClipPreviewProvider {
    struct FileInfo {
        let icon: NSImage
        let isMissing: Bool
    }

    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    /// Deduplicates concurrent decode requests for the same key so `warm` and
    /// `ClipCardView.loadPreview` never decode the same image twice at once.
    private static var inFlightImages: [NSString: Task<NSImage?, Never>] = [:]

    /// Serializes warm-up decodes so prewarming 16 screenshots cannot saturate
    /// all CPU cores while the bar slide animation is running.
    private static let warmQueue = DispatchQueue(label: "pesty.preview.warm", qos: .utility)

    /// The one file a `.file` clip points at when that file is an image. Decided
    /// from the path extension so it is safe to ask on every render.
    static func imageFileURL(for item: ClipItem) -> URL? {
        guard item.type == .file,
              item.fileURLs.count == 1,
              let url = item.fileURLs.first.flatMap(URL.init(string:)),
              url.isFileURL,
              let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) else { return nil }
        return url
    }

    static func showsImage(_ item: ClipItem) -> Bool {
        item.type == .image || imageFileURL(for: item) != nil
    }

    static func cachedImage(for item: ClipItem) -> NSImage? {
        guard let key = imageKey(for: item) else { return nil }
        return images.object(forKey: key)
    }

    static func image(for item: ClipItem, scale: CGFloat) async -> NSImage? {
        guard let key = imageKey(for: item) else { return nil }
        if let cached = images.object(forKey: key) { return cached }
        if let existing = inFlightImages[key] {
            return await existing.value
        }

        let isImageClip = item.type == .image
        let imageURL = isImageClip ? ClipboardStore.shared.imageURL(for: item) : nil
        let fileURL = isImageClip ? nil : imageFileURL(for: item)

        let task = Task<NSImage?, Never> {
            let loaded: NSImage?
            if let url = imageURL {
                loaded = await downsampled(url)
            } else if let url = fileURL {
                loaded = await thumbnail(for: url, scale: scale)
            } else {
                loaded = nil
            }
            if let loaded {
                images.setObject(loaded, forKey: key, cost: cost(of: loaded))
            }
            inFlightImages.removeValue(forKey: key)
            return loaded
        }
        inFlightImages[key] = task
        return await task.value
    }

    static func cachedIcon(for item: ClipItem) -> NSImage? {
        guard let url = firstFileURL(for: item) else { return nil }
        return icons.object(forKey: url.path as NSString)
    }

    /// The file's own Finder icon when it is there, and its type's icon when it
    /// is not: the workspace hands back a blank page for a path that no longer
    /// exists. A file counts as missing only on ENOENT, and never in the
    /// sandboxed build, where access to a copied file does not survive a
    /// relaunch and the stat fails for files that are still there.
    static func fileInfo(for item: ClipItem) async -> FileInfo? {
        guard let url = firstFileURL(for: item) else { return nil }
        let path = url.path
        let status = await Task.detached(priority: .userInitiated) { Self.fileStatus(path) }.value
        guard status == .present else {
            let ext = url.pathExtension.lowercased()
            let typeKey = "uttype:\(ext)" as NSString
            let icon: NSImage
            if let cached = icons.object(forKey: typeKey) {
                icon = cached
            } else {
                icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
                icons.setObject(icon, forKey: typeKey)
            }
            return FileInfo(icon: icon, isMissing: status == .missing && !ClipboardStore.isSandboxed)
        }
        let key = path as NSString
        if let cached = icons.object(forKey: key) { return FileInfo(icon: cached, isMissing: false) }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icons.setObject(icon, forKey: key)
        return FileInfo(icon: icon, isMissing: false)
    }

    static func storePreview(_ image: NSImage, for item: ClipItem) {
        guard let key = imageKey(for: item) else { return }
        images.setObject(image, forKey: key, cost: cost(of: image))
    }

    /// Decodes the first screen of images off the main thread before the bar
    /// is on screen, storing each preview as soon as it finishes and sharing
    /// in-flight tasks with visible cards to avoid duplicate decodes.
    static func warm(_ items: [ClipItem]) {
        for item in items {
            guard showsImage(item),
                  let key = imageKey(for: item),
                  images.object(forKey: key) == nil,
                  inFlightImages[key] == nil else { continue }
            let url = item.type == .image
                ? ClipboardStore.shared.imageURL(for: item)
                : imageFileURL(for: item)
            guard let url else { continue }
            let task = Task<NSImage?, Never> {
                let decoded: NSImage? = await withCheckedContinuation { continuation in
                    warmQueue.async {
                        continuation.resume(returning: Self.decode(url))
                    }
                }
                if let decoded {
                    images.setObject(decoded, forKey: key, cost: cost(of: decoded))
                }
                inFlightImages.removeValue(forKey: key)
                return decoded
            }
            inFlightImages[key] = task
        }
    }

    nonisolated static func decodeThumbnail(at url: URL) -> NSImage? {
        decode(url)
    }

    /// Decodes a thumbnail and caches pixel dimensions straight from in-memory
    /// PNG bytes (e.g. during clipboard capture), avoiding a redundant disk read
    /// immediately after writing the file.
    nonisolated static func decodeThumbnail(from data: Data, cacheURL: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let size = ImagePixelSize.read(from: source) {
            ImagePixelSize.store(size, for: cacheURL)
        }
        return decodeThumbnail(from: source)
    }

    /// The cached `FileInfo` for a clip, if a previous appearance resolved it.
    /// The file itself is not stat'ed: this is the cheap path, and a stale
    /// answer is corrected by the next asynchronous `fileInfo` call.
    static func cachedFileInfo(for item: ClipItem) -> FileInfo? {
        guard let url = firstFileURL(for: item),
              let icon = icons.object(forKey: url.path as NSString) else { return nil }
        return FileInfo(icon: icon, isMissing: false)
    }

    private static func imageKey(for item: ClipItem) -> NSString? {
        if item.type == .image {
            guard let path = ClipboardStore.shared.imageURL(for: item)?.path else { return nil }
            return "\(path)|\(item.imageHash ?? "")" as NSString
        }
        return imageFileURL(for: item)?.path as NSString?
    }

    private static func firstFileURL(for item: ClipItem) -> URL? {
        guard item.type == .file,
              let url = item.fileURLs.first.flatMap(URL.init(string:)),
              url.isFileURL else { return nil }
        return url
    }

    private static func downsampled(_ url: URL) async -> NSImage? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.decode(url))
            }
        }
    }

    private static func thumbnail(for url: URL, scale: CGFloat) async -> NSImage? {
        let side = CGFloat(maxPreviewPixels) / scale
        let request = QLThumbnailGenerator.Request(fileAt: url,
                                                   size: CGSize(width: side, height: side),
                                                   scale: scale,
                                                   representationTypes: .thumbnail)
        let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        return representation?.nsImage
    }

    private static func cost(of image: NSImage) -> Int {
        let rep = image.representations.first
        let width = rep?.pixelsWide ?? Int(image.size.width)
        let height = rep?.pixelsHigh ?? Int(image.size.height)
        return width * height * 4
    }

    private enum FileStatus {
        case present
        case missing
        case unknown
    }

    nonisolated private static func fileStatus(_ path: String) -> FileStatus {
        var info = stat()
        if stat(path, &info) == 0 { return .present }
        return errno == ENOENT ? .missing : .unknown
    }

    nonisolated private static func decode(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // Record pixel dimensions from the already-open image source so the
        // card footer never has to reopen the file on the main thread.
        if let size = ImagePixelSize.read(from: source) {
            ImagePixelSize.store(size, for: url)
        }
        return decodeThumbnail(from: source)
    }

    nonisolated private static func decodeThumbnail(from source: CGImageSource) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPreviewPixels
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
