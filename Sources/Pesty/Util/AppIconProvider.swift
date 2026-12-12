import AppKit
import SwiftUI

@MainActor
enum AppIconProvider {
    /// Pre-resolved band appearance for a card header: color and text contrast
    /// decision computed once per bundle ID or hex string instead of per render.
    struct BandStyle: Equatable {
        let color: Color
        let needsDarkText: Bool
    }

    private static var iconCache: [String: NSImage] = [:]
    private static var colorCache: [String: NSColor] = [:]
    private static var bandStyleCache: [String: BandStyle] = [:]
    private static var hexStyleCache: [String: BandStyle] = [:]
    private static var inFlight: [String: [((BandStyle) -> Void)]] = [:]

    /// Dedicated background queue for icon rasterization and hue sampling so
    /// unseen source apps never block the main thread during scroll or launch.
    private static let workQueue = DispatchQueue(label: "pesty.icon-sampler", qos: .utility)

    /// Display bitmap size for card band icons (72 pt @ 2x Retina covers the
    /// tallest band at `Theme.cardMaxSide = 320` without downsampling a full
    /// 1024 px `.icns` representation on every frame).
    private nonisolated static let iconPixelSize = 144

    /// Fallback for clips with no source app (and for icons without a hue):
    /// a muted slate that sits behind white text in both appearances.
    static let neutral = NSColor(srgbRed: 0.35, green: 0.36, blue: 0.40, alpha: 1)
    static let neutralBandStyle = BandStyle(color: Color(nsColor: neutral), needsDarkText: false)

    static func icon(forBundleID bundleID: String?) -> NSImage {
        guard let bundleID else { return generic }
        if let cached = iconCache[bundleID] { return cached }
        let prepared = Self.loadAndPrepareIconSync(forBundleID: bundleID)
        iconCache[bundleID] = prepared
        return prepared
    }

    /// Cached icon if already prepared, without blocking on LaunchServices or
    /// `.icns` rasterization during a scroll frame.
    static func cachedIcon(forBundleID bundleID: String?) -> NSImage? {
        guard let bundleID else { return generic }
        return iconCache[bundleID]
    }

    /// The color a card's header band takes for this source app.
    ///
    /// Paste tints each card's header with the dominant color of the app that
    /// produced the clip, so the strip reads as a row of colored cards. The
    /// color is sampled from the icon's own artwork: the most common hue among
    /// its saturated pixels, which is the brand color rather than the white or
    /// transparent padding most macOS icons carry.
    static func dominantColor(forBundleID bundleID: String?) -> NSColor {
        guard let bundleID else { return neutral }
        if let cached = colorCache[bundleID] { return cached }
        let image = icon(forBundleID: bundleID)
        let color = sample(from: image) ?? neutral
        storeResolved(bundleID: bundleID, icon: image, color: color)
        return color
    }

    /// O(1) lookup for a card's band style when already cached (or when driven
    /// by a pinboard's hex color). Returns `nil` only for an unseen app bundle
    /// ID that has not been warmed yet.
    static func cachedBandStyle(forBundleID bundleID: String?, boardColorHex: String?) -> BandStyle? {
        if let hex = boardColorHex {
            return bandStyle(forHex: hex)
        }
        guard let bundleID else { return neutralBandStyle }
        return bandStyleCache[bundleID]
    }

    static func bandStyle(forHex hex: String) -> BandStyle? {
        if let cached = hexStyleCache[hex] { return cached }
        guard let nsColor = NSColor(hex: hex) else { return nil }
        let style = BandStyle(color: Color(nsColor: nsColor), needsDarkText: isLight(nsColor))
        hexStyleCache[hex] = style
        return style
    }

    /// Resolves and caches both the pre-scaled icon and dominant band style off
    /// the main thread, invoking `completion` on MainActor once ready.
    static func resolveAsync(forBundleID bundleID: String, completion: ((BandStyle) -> Void)? = nil) {
        if let cached = bandStyleCache[bundleID] {
            completion?(cached)
            return
        }
        if inFlight[bundleID] != nil {
            if let completion { inFlight[bundleID]?.append(completion) }
            return
        }
        inFlight[bundleID] = completion.map { [$0] } ?? []
        workQueue.async {
            let result = Self.prepareOffMain(bundleID: bundleID)
            DispatchQueue.main.async {
                let icon = result.icon ?? generic
                let color = result.color ?? neutral
                let style = storeResolved(bundleID: bundleID, icon: icon, color: color)
                let callbacks = inFlight.removeValue(forKey: bundleID) ?? []
                for callback in callbacks { callback(style) }
            }
        }
    }

    /// Warms icons and dominant colors for `bundleIDs` off the main thread so
    /// cards render their real band color on frame 1 with zero main-thread cost.
    static func warmCache(for bundleIDs: [String]) {
        for bundleID in Set(bundleIDs) where bandStyleCache[bundleID] == nil {
            resolveAsync(forBundleID: bundleID)
        }
    }

    @discardableResult
    private static func storeResolved(bundleID: String, icon: NSImage, color: NSColor) -> BandStyle {
        iconCache[bundleID] = icon
        colorCache[bundleID] = color
        let style = BandStyle(color: Color(nsColor: color), needsDarkText: isLight(color))
        bandStyleCache[bundleID] = style
        return style
    }

    /// Whether a band color is too light for white text. The palette's yellow
    /// is the case this exists for; the threshold sits above orange and green,
    /// so only bands that would genuinely lose the text flip over.
    static func isLight(_ nsColor: NSColor) -> Bool {
        guard let rgb = nsColor.usingColorSpace(.sRGB) else { return false }
        func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.040_45 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(rgb.redComponent)
            + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
        return luminance > 0.55
    }

    // MARK: - Off-main rasterization & sampling

    private struct PreparedIcon: @unchecked Sendable {
        let icon: NSImage?
        let color: NSColor?
    }

    private nonisolated static func prepareOffMain(bundleID: String) -> PreparedIcon {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return PreparedIcon(icon: nil, color: nil)
        }
        let raw = NSWorkspace.shared.icon(forFile: url.path)
        let scaled = rasterizeIcon(raw, pixelSize: iconPixelSize) ?? raw
        let color = sample(from: scaled)
        return PreparedIcon(icon: scaled, color: color)
    }

    private static func loadAndPrepareIconSync(forBundleID bundleID: String) -> NSImage {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return generic
        }
        let raw = NSWorkspace.shared.icon(forFile: url.path)
        return rasterizeIcon(raw, pixelSize: iconPixelSize) ?? raw
    }

    /// Pre-renders a multi-representation `.icns` icon into a single crisp sRGB
    /// bitmap `NSImage` at `pixelSize × pixelSize`, avoiding repeated large
    /// icon decoding and high-quality GPU downsampling on every scroll frame.
    private nonisolated static func rasterizeIcon(_ image: NSImage, pixelSize: Int) -> NSImage? {
        var proposed = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        guard let cgImage = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            return nil
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: pixelSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        guard let output = ctx.makeImage() else { return nil }
        let points = CGFloat(pixelSize) / 2.0
        return NSImage(cgImage: output, size: NSSize(width: points, height: points))
    }

    /// Downsamples the icon and picks its characteristic color.
    ///
    /// A hue histogram weighted by saturation finds a brand color; icons that
    /// are genuinely monochrome (a black logo on white, say) have no saturated
    /// pixels to vote with, so those fall back to the mean of their dark pixels
    /// — which is what makes a black-and-white app's card band read black.
    ///
    /// Uses a pure CoreGraphics `CGContext` with raw RGBA bytes so this can run
    /// safely off the main thread with zero `NSColor` allocations per pixel.
    private nonisolated static func sample(from image: NSImage) -> NSColor? {
        let side = 32
        var proposed = NSRect(x: 0, y: 0, width: side, height: side)
        guard let cgImage = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &bytes,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        var hueWeights = [Double](repeating: 0, count: 24)
        // The band is a vivid brand color, not the average of the icon: keep the
        // most saturated pixel of each hue bucket instead of blending, so a logo
        // with a bright accent on a muted field still reads as that accent.
        var hueBest = [HueSample?](repeating: nil, count: 24)
        var darkSum = (r: 0.0, g: 0.0, b: 0.0, weight: 0.0)

        for index in stride(from: 0, to: side * side * 4, by: 4) {
            let alphaByte = bytes[index + 3]
            guard alphaByte > 128 else { continue }
            let alpha = Double(alphaByte) / 255.0
            // Un-premultiply RGB back to straight sRGB.
            let r = min(1.0, (Double(bytes[index]) / 255.0) / alpha)
            let g = min(1.0, (Double(bytes[index + 1]) / 255.0) / alpha)
            let b = min(1.0, (Double(bytes[index + 2]) / 255.0) / alpha)
            let pixel = hsb(r, g, b)

            if pixel.saturation > 0.30, pixel.brightness > 0.18 {
                let bucket = min(23, Int(pixel.hue * 24))
                let score = pixel.saturation * pixel.brightness
                hueWeights[bucket] += score
                if hueBest[bucket] == nil || hueBest[bucket]!.score < score {
                    hueBest[bucket] = HueSample(hue: pixel.hue,
                                                saturation: pixel.saturation,
                                                brightness: pixel.brightness,
                                                score: score)
                }
            } else if pixel.brightness < 0.35 {
                darkSum.r += r
                darkSum.g += g
                darkSum.b += b
                darkSum.weight += 1
            }
        }

        let totalHue = hueWeights.reduce(0, +)
        let pixelCount = Double(side * side)
        if totalHue > pixelCount * 0.02 {
            // Smooth across neighbouring buckets so a logo split between two
            // shades does not pick the boundary. Written as statements with the
            // types spelled out: as one three-term expression over subscripted
            // arrays the type checker gives up on it in release builds under
            // older toolchains ("unable to type-check in reasonable time").
            let smoothed: [Double] = (0..<24).map { index in
                let previous: Double = hueWeights[(index + 23) % 24]
                let next: Double = hueWeights[(index + 1) % 24]
                let own: Double = hueWeights[index]
                return previous * 0.25 + own + next * 0.25
            }
            guard let peak = smoothed.indices.max(by: { smoothed[$0] < smoothed[$1] }),
                  let best = hueBest[peak] else { return nil }
            return tempered(hue: best.hue,
                            saturation: best.saturation,
                            brightness: best.brightness)
        }

        if darkSum.weight > pixelCount * 0.10 {
            let mean = hsb(darkSum.r / darkSum.weight,
                           darkSum.g / darkSum.weight,
                           darkSum.b / darkSum.weight)
            return tempered(hue: mean.hue,
                            saturation: mean.saturation,
                            brightness: mean.brightness)
        }
        return nil
    }

    private struct HueSample {
        let hue: Double
        let saturation: Double
        let brightness: Double
        let score: Double
    }

    /// Hue in `0..<1`, saturation and brightness in `0...1`, straight from the
    /// sRGB components — the same values `NSColor.getHue` would report, without
    /// the object.
    private nonisolated static func hsb(_ r: Double, _ g: Double, _ b: Double)
        -> (hue: Double, saturation: Double, brightness: Double) {
        let high = max(r, g, b)
        let low = min(r, g, b)
        let delta = high - low
        let brightness = high
        guard delta > 0, high > 0 else { return (0, 0, brightness) }
        let saturation = delta / high
        var hue: Double
        if high == r {
            hue = (g - b) / delta
        } else if high == g {
            hue = 2 + (b - r) / delta
        } else {
            hue = 4 + (r - g) / delta
        }
        hue /= 6
        if hue < 0 { hue += 1 }
        return (hue, saturation, brightness)
    }

    /// Keeps a band vivid enough to read as the app's own color while staying
    /// dark enough for white text: Paste's bands sit between roughly 0.35 and
    /// 0.95 brightness at 0.45 saturation or better.
    private nonisolated static func tempered(hue: Double,
                                             saturation: Double,
                                             brightness: Double) -> NSColor? {
        let clampedSaturation = min(max(saturation, 0.45), 1.0)
        let clampedBrightness = min(max(brightness, 0.32), 0.95)
        return NSColor(hue: CGFloat(hue),
                       saturation: clampedSaturation,
                       brightness: clampedBrightness,
                       alpha: 1).usingColorSpace(.sRGB)
    }

    static let generic: NSImage =
        NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)
        ?? NSImage()
}
