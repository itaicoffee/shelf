import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum ImageUtil {
    public static func cgImage(_ data: Data, maxPixel: Int? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var opts: [CFString: Any] = [kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceShouldCacheImmediately: true]
        if let maxPixel { opts[kCGImageSourceThumbnailMaxPixelSize] = maxPixel }
        else if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
            opts[kCGImageSourceThumbnailMaxPixelSize] = max(w, h)
        }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Draws onto opaque white (JPEG has no alpha; Kindles dislike transparency).
    static func flatten(_ img: CGImage) -> CGImage? {
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    public static func encode(_ img: CGImage, type: UTType, quality: Double = 0.85) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    public static func jpeg(_ data: Data, maxPixel: Int? = nil, quality: Double = 0.85) -> Data? {
        guard let img = cgImage(data, maxPixel: maxPixel), let flat = flatten(img) else { return nil }
        return encode(flat, type: .jpeg, quality: quality)
    }

    public static func png(_ data: Data) -> Data? {
        guard let img = cgImage(data) else { return nil }
        return encode(img, type: .png)
    }

    /// JPEG that fits MOBI's practical per-image limit.
    public static func kindleJPEG(_ data: Data, maxPixel: Int = 1400, maxBytes: Int = 127_000) -> Data? {
        var px = maxPixel
        while px >= 200 {
            guard let img = cgImage(data, maxPixel: px), let flat = flatten(img) else { return nil }
            for q in [0.8, 0.65, 0.5, 0.38] {
                if let d = encode(flat, type: .jpeg, quality: q), d.count <= maxBytes { return d }
            }
            px = px * 3 / 4
        }
        return nil
    }

    public static func isImage(_ d: Data) -> Bool {
        guard d.count > 4 else { return false }
        let b = [d.u8(0), d.u8(1), d.u8(2), d.u8(3)]
        return (b[0] == 0xFF && b[1] == 0xD8) || (b[0] == 0x89 && b[1] == 0x50) || (b[0] == 0x47 && b[1] == 0x49) || (b[0] == 0x42 && b[1] == 0x4D)
    }
}
