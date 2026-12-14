import Foundation

// Voice indicator palette, cosmic V1 (docs/voice/VISUAL_CONTRACT.md §4). Platform-free: takes 48×48 RGBA
// bytes from the LOCAL cached Dispatcher picture (never uploaded) and derives tokens drawn on #000000.

nonisolated struct CompanionVoiceRGB: Equatable, Hashable, Sendable {
    var r: Double, g: Double, b: Double

    init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }

    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        r = Double((v >> 16) & 0xff) / 255; g = Double((v >> 8) & 0xff) / 255; b = Double(v & 0xff) / 255
    }

    var hex: String {
        func c(_ v: Double) -> String { String(format: "%02x", Int((voiceClamp(v) * 255).rounded())) }
        return "#" + c(r) + c(g) + c(b)
    }

    /// WCAG 2.x relative luminance.
    var relativeLuminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// WCAG contrast against the #000000 void.
    var contrastOnBlack: Double { (relativeLuminance + 0.05) / 0.05 }

    /// (hue degrees 0..<360, saturation, lightness, chroma)
    var hsl: (h: Double, s: Double, l: Double, chroma: Double) {
        let mx = max(r, g, b), mn = min(r, g, b), c = mx - mn, l = (mx + mn) / 2
        guard c > 0 else { return (0, 0, l, 0) }
        var h: Double
        if mx == r { h = ((g - b) / c).truncatingRemainder(dividingBy: 6) }
        else if mx == g { h = (b - r) / c + 2 }
        else { h = (r - g) / c + 4 }
        h *= 60; if h < 0 { h += 360 }
        let s = c / (1 - abs(2 * l - 1))
        return (h, s, l, c)
    }

    static func hsl(_ h: Double, _ s: Double, _ l: Double) -> CompanionVoiceRGB {
        let hh = ((h.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let c = (1 - abs(2 * l - 1)) * s, x = c * (1 - abs((hh / 60).truncatingRemainder(dividingBy: 2) - 1)), m = l - c / 2
        let (r1, g1, b1): (Double, Double, Double) = switch hh {
        case ..<60: (c, x, 0)
        case ..<120: (x, c, 0)
        case ..<180: (0, c, x)
        case ..<240: (0, x, c)
        case ..<300: (x, 0, c)
        default: (c, 0, x)
        }
        return .init(r: voiceClamp(r1 + m), g: voiceClamp(g1 + m), b: voiceClamp(b1 + m))
    }
}

nonisolated struct CompanionVoiceIndicatorPalette: Equatable, Sendable {
    enum Source: String, Sendable { case picture, agentColorFallback = "agent_color_fallback" }

    static let attention = CompanionVoiceRGB(hex: CompanionVoiceIndicatorContract.attentionHex)!
    static let sampleSide = 48
    static let minimumContrast = 4.6
    static let minimumHighContrast = 7.0

    let primary: CompanionVoiceRGB
    let secondary: CompanionVoiceRGB
    let deep: CompanionVoiceRGB
    let flare: CompanionVoiceRGB
    let attention: CompanionVoiceRGB
    let source: Source

    /// §4.1: all four dimensions, so a fallbackColor change never returns a stale palette.
    static func cacheKey(pictureKey: String?, fallbackColor: String, highContrast: Bool) -> String {
        "\(pictureKey ?? "none")|\(fallbackColor)|\(highContrast ? "hc" : "std")|\(CompanionVoiceIndicatorContract.version)"
    }

    /// §4.2–4.4. `rgba` is a 48×48 RGBA8 buffer (straight alpha) or nil when there's no readable local picture.
    static func extract(rgba: [UInt8]?, fallbackColor: String, highContrast: Bool) -> CompanionVoiceIndicatorPalette {
        let side = sampleSide
        var bins = [Double](repeating: 0, count: 24)
        var binX = [Double](repeating: 0, count: 24), binY = [Double](repeating: 0, count: 24)
        var chromaSum = 0.0, counted = 0
        if let rgba, rgba.count == side * side * 4 {
            let half = Double(side) / 2
            for y in 0..<side {
                for x in 0..<side {
                    let o = (y * side + x) * 4
                    guard rgba[o + 3] >= 128 else { continue }
                    let px = CompanionVoiceRGB(r: Double(rgba[o]) / 255, g: Double(rgba[o + 1]) / 255, b: Double(rgba[o + 2]) / 255)
                    let (h, _, l, chroma) = px.hsl
                    counted += 1; chromaSum += chroma
                    let dx = (Double(x) + 0.5 - half) / half, dy = (Double(y) + 0.5 - half) / half
                    let maskW = (dx * dx + dy * dy).squareRoot() <= 0.75 ? 1.0 : 0.35
                    let midW = (l < 0.08 || l > 0.92) ? 0.18 : 1.0
                    let weight = maskW * midW * (0.12 + 0.88 * pow(chroma, 1.35))
                    guard chroma > 0 else { continue }
                    let bin = min(23, Int(h / 15))
                    bins[bin] += weight
                    binX[bin] += weight * cos(h * .pi / 180); binY[bin] += weight * sin(h * .pi / 180)
                }
            }
        }
        let meanChroma = counted > 0 ? chromaSum / Double(counted) : 0
        guard counted > 0, meanChroma >= 0.08, bins.reduce(0, +) > 0 else {
            let fallback = CompanionVoiceRGB(hex: fallbackColor) ?? CompanionVoiceRGB(hex: "#5b7cfa")!
            let hsl = fallback.hsl
            return derive(primaryHue: hsl.h, secondaryHue: nil, highContrast: highContrast, source: .agentColorFallback)
        }
        let total = bins.reduce(0, +)
        func cluster(_ i: Int) -> Double { bins[(i + 23) % 24] + bins[i] + bins[(i + 1) % 24] }
        func clusterHue(_ i: Int) -> Double {
            let idx = [(i + 23) % 24, i, (i + 1) % 24]
            let a = atan2(idx.map { binY[$0] }.reduce(0, +), idx.map { binX[$0] }.reduce(0, +)) * 180 / .pi
            return a < 0 ? a + 360 : a
        }
        let peak = (0..<24).max { cluster($0) < cluster($1) }!
        let primaryHue = clusterHue(peak)
        // Secondary: the strongest cluster ≥ 45° away carrying ≥ 22% of the weight.
        let candidates = (0..<24).filter { i in
            let d = abs(Double(i - peak) * 15).truncatingRemainder(dividingBy: 360)
            return min(d, 360 - d) >= 45 && cluster(i) / total >= 0.22
        }
        let secondaryHue = candidates.max { cluster($0) < cluster($1) }.map(clusterHue)
        return derive(primaryHue: primaryHue, secondaryHue: secondaryHue, highContrast: highContrast, source: .picture)
    }

    static func derive(primaryHue: Double, secondaryHue: Double?, highContrast: Bool, source: Source) -> CompanionVoiceIndicatorPalette {
        let target = highContrast ? minimumHighContrast : minimumContrast
        // Blue/indigo reads dark on black: lift it perceptually before the contrast clamp.
        let lifted = (210...285).contains(primaryHue) ? 0.08 : 0
        let primary = lighten(hue: primaryHue, saturation: 0.80, lightness: 0.58 + lifted, toContrast: target)
        let secondary = lighten(hue: secondaryHue ?? primaryHue + 30, saturation: 0.72, lightness: 0.56, toContrast: highContrast ? 4.6 : 3.0)
        return .init(primary: primary, secondary: secondary,
                     deep: .hsl(primaryHue, 0.78, 0.19),
                     flare: .hsl(primaryHue - 6, 0.90, 0.90),
                     attention: attention, source: source)
    }

    /// Raises lightness until the colour meets `contrast` on black (WCAG), keeping the hue.
    static func lighten(hue: Double, saturation: Double, lightness: Double, toContrast contrast: Double) -> CompanionVoiceRGB {
        var l = lightness
        var c = CompanionVoiceRGB.hsl(hue, saturation, l)
        while c.contrastOnBlack < contrast, l < 0.98 {
            l = min(0.98, l + 0.01); c = .hsl(hue, saturation, l)
        }
        return c
    }
}

/// Bounded LRU (§4.1). `release` runs on every eviction and on `removeAll()` (unmount), so cached sprites or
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
