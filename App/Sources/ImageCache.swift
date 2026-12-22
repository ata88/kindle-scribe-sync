import AppKit
import ImageIO
import SwiftUI

/// Decodes images off the main thread at the size they are shown and keeps them
/// in memory – the main reason scrolling is smooth now.
actor ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, CGImage>()

    init() { cache.totalCostLimit = 160 * 1024 * 1024 }

    func image(at url: URL, maxPixel: Int) -> CGImage? {
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
            .timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(maxPixel)|\(mtime)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = Self.forScreen(decoded)
        cache.setObject(img, forKey: key, cost: img.bytesPerRow * img.height)
        return img
    }

    /// The pixels in the form the screen takes them. Grey or paletted scans would otherwise be converted
    /// on the main thread, in the moment they are shown for the first time.
    private static func forScreen(_ image: CGImage) -> CGImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage() ?? image
    }

    func purge() { cache.removeAllObjects() }
}

/// SwiftUI image backed by `ImageCache`; shows a calm placeholder until decoded.
struct CachedImage: View {
    let url: URL?
    var maxPixel: Int = 800
    var contentMode: ContentMode = .fit
    var placeholderAspect: CGFloat = 0.707
    /// Changes when the file behind `url` was rewritten (same name, new content).
    var revision: String = ""

    @State private var image: CGImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(Color.secondary.opacity(0.08))
                    .aspectRatio(placeholderAspect, contentMode: contentMode)
            }
        }
        .task(id: "\(url?.path ?? "")|\(revision)") {
            guard let url else { return }
            let px = Int(Double(maxPixel) * Double(scale))
            image = await ImageCache.shared.image(at: url, maxPixel: px)
        }
    }
}
