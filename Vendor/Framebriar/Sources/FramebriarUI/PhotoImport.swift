import CoreGraphics
import Foundation
import ImageIO

/// Turns a picked photo into the PNG the user reviews. Separated from the picker so pixels, limits and
/// cancellation are deterministic in tests. Only visible pixels survive: no source metadata.
enum PhotoImport {
    /// The picked file, its pixels or the PNG made from it is over the limits, or it isn't an image.
    struct Unusable: Error {}

    /// Rejects an image over the report limits and never shrinks one to fit. Decoding isn't interruptible,
    /// so cancellation is checked before each costly step and once more before returning.
    static func reviewablePNG(_ data: Data) throws -> Data {
        try Task.checkCancellation()
        guard data.count <= ShakeScreenshot.maxPNGBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= ShakeScreenshot.maxDimension, height <= ShakeScreenshot.maxDimension,
              width * height <= ShakeScreenshot.maxPixels else { throw Unusable() }
        try Task.checkCancellation()
        // The PNG carries no orientation, so a rotated or mirrored photo has to be drawn as it's displayed.
        // An upright one isn't redrawn, which keeps its pixels exactly.
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        guard let image = (2...8).contains(orientation) ? ScreenshotFlattener.upright(data) : CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Unusable() }
        try Task.checkCancellation()
        guard let png = ShakeScreenshot.png(image), png.count <= ShakeScreenshot.maxPNGBytes else { throw Unusable() }
        try Task.checkCancellation()
        return png
    }
}
