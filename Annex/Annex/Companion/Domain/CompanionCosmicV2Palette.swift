#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

// Cosmic V2 backdrop-aware multi-colour palette extraction and contrast tuning.
// Port of desktop src/renderer/features/dispatcher/voice/indicator-v2/indicator-v2-palette.ts
// (PR #5200, aeaa03228). Pure Foundation; local-only pixels; never reads network URLs.

nonisolated enum CompanionCosmicV2Tint: String, CaseIterable, Equatable, Hashable, Sendable {
    case primary
    case secondary
    case analogous
    case flare
    case spark
}

nonisolated enum CompanionCosmicV2BackdropMode: String, Equatable, Hashable, Sendable {
    case dark
    case light
}

nonisolated enum CompanionCosmicV2Composite: String, Equatable, Hashable, Sendable {
    case lighter
    case sourceOver = "source-over"
}

/// 8-bit sRGB colour matching desktop's integer `{ r, g, b }` channels (0...255) for exact parity.
nonisolated struct CompanionCosmicV2RGB: Equatable, Hashable, Sendable {
    let r: Int
    let g: Int
    let b: Int

    init(r: Int, g: Int, b: Int) {
        self.r = min(255, max(0, r))
        self.g = min(255, max(0, g))
        self.b = min(255, max(0, b))
    }

    var red: Double { Double(r) / 255.0 }
    var green: Double { Double(g) / 255.0 }
    var blue: Double { Double(b) / 255.0 }

    var hex: String {
        String(format: "#%02x%02x%02x", r, g, b)
    }

    /// Parse `#rrggbb` or `rrggbb` (6 hex digits), matching desktop `hexToRgb`.
    static func fromHex(_ hex: String) -> CompanionCosmicV2RGB? {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard body.count == 6, body.allSatisfy(\.isHexDigit), let value = UInt32(body, radix: 16) else {
            return nil
        }
        return CompanionCosmicV2RGB(
            r: Int((value >> 16) & 0xff),
            g: Int((value >> 8) & 0xff),
            b: Int(value & 0xff)
        )
    }

    /// WCAG 2.x relative luminance.
    var relativeLuminance: Double {
        func linearize(_ value: Int) -> Double {
            let c = Double(value) / 255.0
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    /// WCAG contrast ratio between two RGB colours.
    static func contrastBetween(_ a: CompanionCosmicV2RGB, _ b: CompanionCosmicV2RGB) -> Double {
        let la = a.relativeLuminance
        let lb = b.relativeLuminance
        let hi = max(la, lb)
        let lo = min(la, lb)
        return (hi + 0.05) / (lo + 0.05)
    }

    /// Convert RGB (0...255) to HSL (`h` in 0..<360, `s` and `l` in 0...1), matching desktop `rgbToHsl`.
    var hsl: (h: Double, s: Double, l: Double) {
        let rn = Double(r) / 255.0
        let gn = Double(g) / 255.0
        let bn = Double(b) / 255.0
        let hi = max(rn, gn, bn)
        let lo = min(rn, gn, bn)
        let l = (hi + lo) / 2.0
        if hi == lo { return (0.0, 0.0, l) }
        let d = hi - lo
        let s = l > 0.5 ? d / (2.0 - hi - lo) : d / (hi + lo)
        let h: Double
        if hi == rn {
            h = (gn - bn) / d + (gn < bn ? 6.0 : 0.0)
        } else if hi == gn {
            h = (bn - rn) / d + 2.0
        } else {
            h = (rn - gn) / d + 4.0
        }
        return (h * 60.0, s, l)
    }

    /// Convert HSL (`h` degrees, `s` and `l` 0...1) to integer RGB (0...255), matching desktop `hslToRgb`.
    static func fromHsl(h: Double, s: Double, l: Double) -> CompanionCosmicV2RGB {
        let hue = CompanionCosmicV2Palette.wrapHue(h) / 360.0
        let sat = min(1.0, max(0.0, s))
        let lig = min(1.0, max(0.0, l))
        if sat == 0 {
            let v = Int((lig * 255.0).rounded())
            return CompanionCosmicV2RGB(r: v, g: v, b: v)
        }
        let q = lig < 0.5 ? lig * (1.0 + sat) : lig + sat - lig * sat
        let p = 2.0 * lig - q
        func component(_ t: Double) -> Double {
            let tt = t < 0 ? t + 1.0 : (t > 1 ? t - 1.0 : t)
            if tt < 1.0 / 6.0 { return p + (q - p) * 6.0 * tt }
            if tt < 1.0 / 2.0 { return q }
            if tt < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - tt) * 6.0 }
            return p
        }
        return CompanionCosmicV2RGB(
            r: Int((component(hue + 1.0 / 3.0) * 255.0).rounded()),
            g: Int((component(hue) * 255.0).rounded()),
            b: Int((component(hue - 1.0 / 3.0) * 255.0).rounded())
        )
    }

    /// Parse CSS `rgb()`, `rgba()`, `#rrggbb`, or space-separated `"r g b"`, rejecting transparent (`alpha < 0.05`).
    static func parseCssColor(_ css: String?) -> CompanionCosmicV2RGB? {
        guard let css else { return nil }
        let trimmed = css.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "transparent" else { return nil }

        if let hex = fromHex(trimmed) { return hex }

        let lower = trimmed.lowercased()
        if (lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(")), trimmed.hasSuffix(")") {
            guard let open = trimmed.firstIndex(of: "("), let close = trimmed.lastIndex(of: ")") else { return nil }
            let inner = String(trimmed[trimmed.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            // Split on commas, slashes, or whitespace while preserving numeric tokens (with optional trailing %).
            let tokens = inner.split { $0 == "," || $0 == "/" || $0.isWhitespace }.map(String.init)
            guard tokens.count == 3 || tokens.count == 4 else { return nil }
            guard let r = Double(tokens[0]), let g = Double(tokens[1]), let b = Double(tokens[2]),
                  r.isFinite, g.isFinite, b.isFinite else { return nil }
            if tokens.count == 4 {
                let rawAlpha = tokens[3]
                let alpha: Double?
                if rawAlpha.hasSuffix("%") {
                    alpha = Double(rawAlpha.dropLast()).map { $0 / 100.0 }
                } else {
                    alpha = Double(rawAlpha)
                }
                guard let alpha, alpha.isFinite, alpha >= 0.05 else { return nil }
            }
            return CompanionCosmicV2RGB(r: Int(r.rounded()), g: Int(g.rounded()), b: Int(b.rounded()))
        }

        // Space-separated RGB channel triplet (e.g. Clubhouse's --ctp-base: "11 26 36").
        let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if parts.count == 3,
           let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]),
           r.isFinite, g.isFinite, b.isFinite {
            return CompanionCosmicV2RGB(r: Int(r.rounded()), g: Int(g.rounded()), b: Int(b.rounded()))
        }
        return nil
    }
}

/// Analyzed stage backdrop colour (computed once per measure/theme change, never per frame).
nonisolated struct CompanionCosmicV2Backdrop: Equatable, Hashable, Sendable {
    static let defaultRGB = CompanionCosmicV2RGB(r: 0x0b, g: 0x1a, b: 0x24)
    static let `default` = CompanionCosmicV2Backdrop.from(rgb: defaultRGB)

    let rgb: CompanionCosmicV2RGB
    let lum: Double
    let hue: Double
    let chroma: Double
    let mode: CompanionCosmicV2BackdropMode
    /// Quantized cache key (`r>>2,g>>2,b>>2`) so sub-pixel rounding shares cache entries.
    let key: String

    static func from(rgb: CompanionCosmicV2RGB) -> CompanionCosmicV2Backdrop {
        let clean = CompanionCosmicV2RGB(r: rgb.r, g: rgb.g, b: rgb.b)
        let lum = clean.relativeLuminance
        let chroma = Double(max(clean.r, clean.g, clean.b) - min(clean.r, clean.g, clean.b)) / 255.0
        let hue = clean.hsl.h
        let mode: CompanionCosmicV2BackdropMode = lum >= 0.35 ? .light : .dark
        let key = "\(clean.r >> 2),\(clean.g >> 2),\(clean.b >> 2)"
        return CompanionCosmicV2Backdrop(rgb: clean, lum: lum, hue: hue, chroma: chroma, mode: mode, key: key)
    }
}

/// Backdrop-aware multi-colour Cosmic V2 palette.
nonisolated struct CompanionCosmicV2Palette: Equatable, Sendable {
    nonisolated enum Source: String, Equatable, Hashable, Sendable {
        case picture
        case agentColorFallback = "agent_color_fallback"
    }

    static let attentionRGB = CompanionCosmicV2RGB(r: 0xf5, g: 0xb9, b: 0x42)
    static let sampleSize = 48
    static let hueBins = 24
    static let minMeanChroma = 0.08
    static let contrastStd = 4.6
    static let contrastHigh = 7.0
    static let cacheCapacity = 24
    static let spritePx = 32

    /// Dominant dust tint (~55%).
    let primary: CompanionCosmicV2RGB
    /// Second cluster from picture (>=45 deg away) or harmonic +38 deg (~20%).
    let secondary: CompanionCosmicV2RGB
    /// Analogous harmonic shift (~12%) for cosmic depth.
    let analogous: CompanionCosmicV2RGB
    /// Luminous highlight / crest emitter (~8%).
    let flare: CompanionCosmicV2RGB
    /// Sparse jewel-like counterpoint spark (~5%).
    let spark: CompanionCosmicV2RGB
    /// Calm amber approval beacon.
    let attention: CompanionCosmicV2RGB
    /// Opaque backing fill behind the avatar disc so transparent PNGs occlude rear dust.
    let discFill: CompanionCosmicV2RGB
    /// Subtle 1 pt rim around the avatar disc.
    let rimStroke: CompanionCosmicV2RGB
    /// Dark vs light backdrop rendering mode.
    let mode: CompanionCosmicV2BackdropMode
    /// Composite mode: `.lighter` on dark backdrops, `.sourceOver` on light backdrops.
    let composite: CompanionCosmicV2Composite
    let source: Source

    subscript(_ tint: CompanionCosmicV2Tint) -> CompanionCosmicV2RGB {
        switch tint {
        case .primary: primary
        case .secondary: secondary
        case .analogous: analogous
        case .flare: flare
        case .spark: spark
        }
    }

    static func wrapHue(_ h: Double) -> Double {
        let m = h.truncatingRemainder(dividingBy: 360.0)
        return m < 0 ? m + 360.0 : m
    }

    static func hueDist(_ a: Double, _ b: Double) -> Double {
        let d = abs(wrapHue(a) - wrapHue(b))
        return min(d, 360.0 - d)
    }

    static func signedHueDelta(from: Double, to: Double) -> Double {
        let d = wrapHue(to - from)
        return d > 180.0 ? d - 360.0 : d
    }

    private static func separateFromBackdropHue(_ hue: Double, backdrop: CompanionCosmicV2Backdrop, minSeparation: Double = 26.0) -> Double {
        if backdrop.chroma < 0.045 { return wrapHue(hue) }
        let dist = hueDist(hue, backdrop.hue)
        if dist >= minSeparation { return wrapHue(hue) }
        let delta = signedHueDelta(from: backdrop.hue, to: hue)
        let dir = delta >= 0 ? 1.0 : -1.0
        return wrapHue(backdrop.hue + dir * minSeparation)
    }

    private static func contrastSafeTint(
        h: Double,
        s: Double,
        l: Double,
        backdrop: CompanionCosmicV2Backdrop,
        floor: Double
    ) -> CompanionCosmicV2RGB {
        let hue = wrapHue(h)
        let sat = max(0.42, min(1.0, s))
        if backdrop.mode == .dark {
            var lig = max(0.54, min(0.84, l)) + (hue >= 210.0 && hue <= 285.0 ? 0.07 : 0.0)
            var c = CompanionCosmicV2RGB.fromHsl(h: hue, s: sat, l: lig)
            while CompanionCosmicV2RGB.contrastBetween(c, backdrop.rgb) < floor && lig < 0.96 {
                lig += 0.025
                c = CompanionCosmicV2RGB.fromHsl(h: hue, s: sat, l: lig)
            }
            return c
        }
        var lig = min(0.46, max(0.18, l * 0.65))
        var c = CompanionCosmicV2RGB.fromHsl(h: hue, s: max(0.55, sat), l: lig)
        while CompanionCosmicV2RGB.contrastBetween(c, backdrop.rgb) < floor && lig > 0.08 {
            lig -= 0.025
            c = CompanionCosmicV2RGB.fromHsl(h: hue, s: max(0.55, sat), l: lig)
        }
        return c
    }

    private static func buildTokens(
        h: Double,
        s: Double,
        l: Double,
        secondaryHue: Double,
        sparkHue: Double,
        highContrast: Bool,
        backdrop: CompanionCosmicV2Backdrop,
        source: Source
    ) -> CompanionCosmicV2Palette {
        let floor = highContrast ? contrastHigh : contrastStd
        let dark = backdrop.mode == .dark

        let primaryHue = separateFromBackdropHue(h, backdrop: backdrop, minSeparation: 22.0)
        let primarySat = max(0.52, min(0.95, s))
        let primary = contrastSafeTint(h: primaryHue, s: primarySat, l: dark ? max(0.62, l) : l, backdrop: backdrop, floor: floor)
        let ps = primary.hsl

        let secHue = separateFromBackdropHue(secondaryHue, backdrop: backdrop, minSeparation: 26.0)
        let secondary = contrastSafeTint(
            h: secHue,
            s: max(0.5, primarySat * 0.92),
            l: dark ? max(0.6, ps.l * 0.95) : ps.l,
            backdrop: backdrop,
            floor: max(3.6, floor - 0.8)
        )

        let secDelta = signedHueDelta(from: primaryHue, to: secHue)
        let rawAnaHue = primaryHue + (secDelta >= 0 ? -32.0 : 32.0)
        let anaHue = separateFromBackdropHue(rawAnaHue, backdrop: backdrop, minSeparation: 26.0)
        let analogous = contrastSafeTint(
            h: anaHue,
            s: max(0.48, primarySat * 0.88),
            l: dark ? max(0.58, ps.l * 0.92) : ps.l,
            backdrop: backdrop,
            floor: max(3.4, floor - 1.0)
        )

        let flareHue = wrapHue(primaryHue - 8.0)
        let flare = dark
            ? CompanionCosmicV2RGB.fromHsl(h: flareHue, s: max(0.45, primarySat * 0.72), l: highContrast ? 0.94 : 0.89)
            : contrastSafeTint(h: flareHue, s: max(0.68, primarySat), l: 0.22, backdrop: backdrop, floor: floor)

        let spHue = separateFromBackdropHue(sparkHue, backdrop: backdrop, minSeparation: 28.0)
        let spark = contrastSafeTint(
            h: spHue,
            s: max(0.62, primarySat),
            l: dark ? 0.74 : 0.34,
            backdrop: backdrop,
            floor: max(4.0, floor - 0.5)
        )

        let discFill: CompanionCosmicV2RGB = dark
            ? CompanionCosmicV2RGB(
                r: Int((Double(backdrop.rgb.r) * 0.78 + Double(primary.r) * 0.08).rounded()),
                g: Int((Double(backdrop.rgb.g) * 0.78 + Double(primary.g) * 0.08).rounded()),
                b: Int((Double(backdrop.rgb.b) * 0.78 + Double(primary.b) * 0.08).rounded())
            )
            : CompanionCosmicV2RGB(
                r: Int((Double(backdrop.rgb.r) * 0.92 + Double(primary.r) * 0.08).rounded()),
                g: Int((Double(backdrop.rgb.g) * 0.92 + Double(primary.g) * 0.08).rounded()),
                b: Int((Double(backdrop.rgb.b) * 0.92 + Double(primary.b) * 0.08).rounded())
            )

        return CompanionCosmicV2Palette(
            primary: primary,
            secondary: secondary,
            analogous: analogous,
            flare: flare,
            spark: spark,
            attention: attentionRGB,
            discFill: discFill,
            rimStroke: dark ? primary : flare,
            mode: backdrop.mode,
            composite: dark ? .lighter : .sourceOver,
            source: source
        )
    }

    /// Clubhouse desktop `AGENT_COLORS` palette ids (copied here as nonisolated for strict concurrency & parity).
    static let agentColorHexById: [String: String] = [
        "indigo": "#6366f1",
        "emerald": "#10b981",
        "amber": "#f59e0b",
        "rose": "#f43f5e",
        "cyan": "#06b6d4",
        "violet": "#8b5cf6",
        "orange": "#f97316",
        "teal": "#14b8a6"
    ]

    /// Resolve an agent colour id (Clubhouse `AGENT_COLORS`) or `#rrggbb` hex, falling back to indigo `#6366f1`.
    static func resolveAgentColor(_ color: String) -> CompanionCosmicV2RGB {
        if let hex = CompanionCosmicV2RGB.fromHex(color) { return hex }
        if let mapped = agentColorHexById[color], let hex = CompanionCosmicV2RGB.fromHex(mapped) {
            return hex
        }
        return CompanionCosmicV2RGB(r: 99, g: 102, b: 241)
    }

    /// Build a backdrop-aware V2 palette from an agent colour id or hex string.
    static func fromColor(
        _ color: String,
        highContrast: Bool = false,
        backdrop: CompanionCosmicV2Backdrop = .default
    ) -> CompanionCosmicV2Palette {
        let base = resolveAgentColor(color)
        let (h, s, l) = base.hsl
        return buildTokens(
            h: h,
            s: s,
            l: l,
            secondaryHue: h + 38.0,
            sparkHue: h + 135.0,
            highContrast: highContrast,
            backdrop: backdrop,
            source: .agentColorFallback
        )
    }

    private struct HueBin {
        var w: Double = 0
        var x: Double = 0
        var y: Double = 0
        var s: Double = 0
        var l: Double = 0
    }

    /// Extract a backdrop-aware multi-colour palette from a locally cached picture's RGBA8 buffer (straight alpha).
    /// Transparent pixels (`a < 128`) are ignored; low-chroma pictures fall back to `fallbackColor`.
    static func fromPixels(
        _ rgba: [UInt8]?,
        fallbackColor: String,
        highContrast: Bool = false,
        backdrop: CompanionCosmicV2Backdrop = .default
    ) -> CompanionCosmicV2Palette {
        guard let rgba else { return fromColor(fallbackColor, highContrast: highContrast, backdrop: backdrop) }
        let count = rgba.count / 4
        let side = Int(Double(count).squareRoot().rounded())
        guard side >= 2, side * side == count else {
            return fromColor(fallbackColor, highContrast: highContrast, backdrop: backdrop)
        }

        let c0 = Double(side - 1) / 2.0
        var bins = [HueBin](repeating: HueBin(), count: hueBins)
        var chromaSum = 0.0
        var voters = 0

        for i in 0..<count {
            let offset = i * 4
            let a = rgba[offset + 3]
            if a < 128 { continue }
            let c = CompanionCosmicV2RGB(r: Int(rgba[offset]), g: Int(rgba[offset + 1]), b: Int(rgba[offset + 2]))
            let chroma = Double(max(c.r, c.g, c.b) - min(c.r, c.g, c.b)) / 255.0
            let (h, s, l) = c.hsl
            voters += 1
            chromaSum += chroma
            let px = Double(i % side)
            let py = Double(i / side)
            let rad = hypot(px - c0, py - c0) / (Double(side) / 2.0)
            let maskW = rad <= 0.78 ? 1.0 : 0.35
            let midW = (l < 0.08 || l > 0.92) ? 0.18 : 1.0
            let w = maskW * midW * (0.12 + 0.88 * pow(chroma, 1.35))
            let binIdx = min(hueBins - 1, Int(floor(wrapHue(h) / (360.0 / Double(hueBins)))))
            let rad2 = h * Double.pi / 180.0
            bins[binIdx].w += w
            bins[binIdx].x += cos(rad2) * w
            bins[binIdx].y += sin(rad2) * w
            bins[binIdx].s += s * w
            bins[binIdx].l += l * w
        }

        if voters == 0 || (chromaSum / Double(voters)) < minMeanChroma {
            return fromColor(fallbackColor, highContrast: highContrast, backdrop: backdrop)
        }

        func cluster(_ i: Int) -> (HueBin, HueBin, HueBin) {
            (bins[(i - 1 + hueBins) % hueBins], bins[i % hueBins], bins[(i + 1) % hueBins])
        }
        func clusterW(_ i: Int) -> Double {
            let (b0, b1, b2) = cluster(i)
            return b0.w + b1.w + b2.w
        }
        func clusterMean(_ i: Int) -> (h: Double, s: Double, l: Double, w: Double) {
            let (b0, b1, b2) = cluster(i)
            let cw = b0.w + b1.w + b2.w
            let denom = cw > 0 ? cw : 1.0
            let x = b0.x + b1.x + b2.x
            let y = b0.y + b1.y + b2.y
            return (
                h: wrapHue(atan2(y, x) * 180.0 / Double.pi),
                s: (b0.s + b1.s + b2.s) / denom,
                l: (b0.l + b1.l + b2.l) / denom,
                w: cw
            )
        }

        let totalSum = bins.reduce(0.0) { $0 + $1.w }
        let total = totalSum > 0 ? totalSum : 1.0

        var peak = 0
        for i in 1..<hueBins {
            if clusterW(i) > clusterW(peak) { peak = i }
        }
        let primary = clusterMean(peak)

        var secondaryHue = primary.h + 38.0
        var bestSec = 0.0
        for i in 0..<hueBins {
            let m = clusterMean(i)
            if m.w > bestSec && (m.w / total) >= 0.18 && hueDist(m.h, primary.h) >= 45.0 {
                bestSec = m.w
                secondaryHue = m.h
            }
        }

        var sparkHue = primary.h + 135.0
        var bestSpark = 0.0
        for i in 0..<hueBins {
            let m = clusterMean(i)
            if m.w > bestSpark
                && (m.w / total) >= 0.08
                && hueDist(m.h, primary.h) >= 75.0
                && hueDist(m.h, secondaryHue) >= 35.0 {
                bestSpark = m.w
                sparkHue = m.h
            }
        }

        return buildTokens(
            h: primary.h,
            s: primary.s,
            l: primary.l,
            secondaryHue: secondaryHue,
            sparkHue: sparkHue,
            highContrast: highContrast,
            backdrop: backdrop,
            source: .picture
        )
    }

    /// Cache key incorporating picture, fallback colour, contrast, quantized backdrop, and V2 version.
    static func cacheKey(
        pictureKey: String?,
        fallbackColor: String,
        highContrast: Bool,
        backdropKey: String
    ) -> String {
        "\(pictureKey ?? "none")|\(fallbackColor)|\(highContrast ? "hc" : "std")|\(backdropKey)|\(CompanionCosmicV2Contract.version)"
    }
}

#if canImport(CoreGraphics)
extension CompanionCosmicV2Palette {
    /// Downsamples a local image to the 48×48 RGBA8 buffer the palette extractor reads. In memory only.
    static func paletteSample(_ image: CGImage) -> [UInt8]? {
        let side = sampleSize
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
