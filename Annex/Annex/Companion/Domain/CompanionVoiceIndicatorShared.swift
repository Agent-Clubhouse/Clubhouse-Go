import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Small helpers used by the Cosmic voice indicator: an sRGB value, a bounded cache and the local picture sampler.

@inline(__always) nonisolated func voiceClamp(_ v: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double { v < lo ? lo : v > hi ? hi : v }

nonisolated struct CompanionVoiceRGB: Equatable, Hashable, Sendable {
    var r: Double, g: Double, b: Double

    init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }

    var hex: String {
        func c(_ v: Double) -> String { String(format: "%02x", Int((voiceClamp(v) * 255).rounded())) }
        return "#" + c(r) + c(g) + c(b)
    }
}

/// Bounded LRU. `release` runs on every eviction and on `removeAll()` (unmount), so cached sprites or
/// textures are disposed rather than leaked. Never an unbounded map.
nonisolated final class CompanionVoiceLRU<Key: Hashable, Value> {
    // ARC-only teardown: values and a closure; no tasks or observers; see docs/isolated-deinit.md.
    nonisolated deinit {}

    let capacity: Int
    private var values: [Key: Value] = [:]
    private var order: [Key] = []
    private let release: (Value) -> Void

    init(capacity: Int, release: @escaping (Value) -> Void = { _ in }) {
        precondition(capacity > 0)
        self.capacity = capacity; self.release = release
    }

    var count: Int { values.count }
    var keys: [Key] { order }

    func value(for key: Key) -> Value? {
        guard let v = values[key] else { return nil }
        touch(key); return v
    }

    func value(for key: Key, orInsert make: () -> Value) -> Value {
        if let v = value(for: key) { return v }
        let v = make()
        values[key] = v; order.append(key)
        while order.count > capacity {
            let evicted = order.removeFirst()
            if let old = values.removeValue(forKey: evicted) { release(old) }
        }
        return v
    }

    func removeAll() {
        let old = order.compactMap { values[$0] }
        values.removeAll(); order.removeAll()
        old.forEach(release)
    }

    private func touch(_ key: Key) {
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
    }
}

#if canImport(CoreGraphics)
nonisolated enum CompanionVoiceIndicatorRenderer {
    /// Downsamples a local image to the 48×48 RGBA8 buffer the palette extractor reads. In memory only.
    static func paletteSample(_ image: CGImage) -> [UInt8]? {
        let side = CompanionCosmicV2Palette.sampleSize
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let ok: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return nil }
        // Un-premultiply so hue/chroma match the straight-alpha reference.
        for o in stride(from: 0, to: bytes.count, by: 4) {
            let a = Int(bytes[o + 3]); guard a > 0, a < 255 else { continue }
            for k in 0..<3 { bytes[o + k] = UInt8(min(255, Int(bytes[o + k]) * 255 / a)) }
        }
        return bytes
    }
}
#endif
