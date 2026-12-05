import UIKit

/// Decode to one known RGBA layout. A missing/out-of-bounds region fails rather than clipping the oracle.
/// Median fill and the 2% ink core are measured within each separate text/glyph region, not borrowed from palette values.
struct HeaderContrastPixels {
    struct Sample {
        let background: Double
        let foreground: Double
        let count: Int
        var contrast: Double { (max(background, foreground) + 0.05) / (min(background, foreground) + 0.05) }
    }
    let width: Int
    let height: Int
    private let rgba: [UInt8]
    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        self.width = width; self.height = height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let decoded = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard decoded else { return nil }
        rgba = bytes
    }
    func sample(_ rect: CGRect, scale: CGFloat, lightLabels: Bool) -> Sample? {
        guard scale.isFinite, scale > 0, rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite else { return nil }
        let px = rect.applying(.init(scaleX: scale, y: scale)).integral
        guard !px.isEmpty, !px.isInfinite,
              px.minX.isFinite, px.minY.isFinite,
              CGRect(x: 0, y: 0, width: width, height: height).contains(px) else { return nil }
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        var values: [Double] = []
        for y in Int(px.minY)..<Int(px.maxY) {
            for x in Int(px.minX)..<Int(px.maxX) {
                let i = (y * width + x) * 4
                values.append(0.2126 * linear(Double(rgba[i]) / 255) + 0.7152 * linear(Double(rgba[i + 1]) / 255)
                              + 0.0722 * linear(Double(rgba[i + 2]) / 255))
            }
        }
        guard values.count >= 20 else { return nil }
        values.sort()
        return Sample(background: values[values.count / 2],
                      foreground: values[min(values.count - 1, Int(Double(values.count) * (lightLabels ? 0.98 : 0.02)))],
                      count: values.count)
    }
}
