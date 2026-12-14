#if canImport(CoreGraphics)
import CoreGraphics
import Foundation

// Voice indicator renderer, cosmic V1 (docs/voice/VISUAL_CONTRACT.md §3–5). Draws into any CGContext with a
// y-down, point-sized coordinate space (SwiftUI Canvas's `withCGContext`, or a flipped bitmap in tests).
// Everything it draws is contained inside 0.86 × half (the contract allows up to 0.88) and fades smoothly
// to zero alpha before that, so there's no square glow edge and no hard crop.

/// Pre-rendered soft dust sprites for one palette (§5 Canvas2D hint). Cached with the palette in a bounded LRU
/// and released on eviction or unmount.
nonisolated final class CompanionVoiceIndicatorSprites {
    // ARC-only teardown: immutable CGImages; no tasks or observers; see docs/isolated-deinit.md.
    nonisolated deinit {}

    let palette: CompanionVoiceIndicatorPalette
    let deep: CGImage, secondary: CGImage, primary: CGImage, flare: CGImage, attention: CGImage

    init?(palette: CompanionVoiceIndicatorPalette) {
        func make(_ c: CompanionVoiceRGB, hot: Bool, size: Int) -> CGImage? {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            let stops: [(Double, CompanionVoiceRGB, Double)] = hot
                ? [(0, .init(r: 1, g: 1, b: 1), 0.95), (0.22, c, 0.78), (0.55, c, 0.22), (1, c, 0)]
                : [(0, c, 0.55), (0.38, c, 0.24), (0.72, c, 0.06), (1, c, 0)]
            let colors = stops.map { CGColor(srgbRed: $0.1.r, green: $0.1.g, blue: $0.1.b, alpha: $0.2) } as CFArray
            guard let gradient = CGGradient(colorsSpace: space, colors: colors, locations: stops.map { CGFloat($0.0) }) else { return nil }
            let h = CGFloat(size) / 2
            ctx.drawRadialGradient(gradient, startCenter: CGPoint(x: h, y: h), startRadius: 0,
                                   endCenter: CGPoint(x: h, y: h), endRadius: h, options: [])
            return ctx.makeImage()
        }
        guard let deep = make(palette.deep, hot: false, size: 64), let secondary = make(palette.secondary, hot: false, size: 64),
              let primary = make(palette.primary, hot: false, size: 64), let flare = make(palette.flare, hot: true, size: 48),
              let attention = make(palette.attention, hot: false, size: 48) else { return nil }
        self.palette = palette
        self.deep = deep; self.secondary = secondary; self.primary = primary; self.flare = flare; self.attention = attention
    }
}

nonisolated enum CompanionVoiceIndicatorRenderer {
    static let tau = 2 * Double.pi
    /// Our containment radius (fraction of half): tighter than the contract's 0.88 so blur never reaches it.
    static let drawExtent = 0.86
    static let edgeFadeStart = 0.68

    /// Shared geometry so SwiftUI can place the picture or initials exactly over the drawn badge.
    struct Layout: Equatable, Sendable {
        let size: Double
        var half: Double { size / 2 }
        var scale: Double { size / 540 }
        var isCompact: Bool { size <= CompanionVoiceIndicatorContract.compactSize }
        var center: CGPoint { CGPoint(x: half, y: half) }
        var showsBadge: Bool { !isCompact }
        var badgeRadius: Double { max(14, (21 * scale).rounded()) }
        var badgeCenter: CGPoint { CGPoint(x: half, y: half - max(30, (44 * scale).rounded())) }
        var barCount: Int { isCompact ? CompanionVoiceIndicatorContract.compactBarCount : CompanionVoiceIndicatorContract.barCount }
        var showsHarmonicTrace: Bool { size >= CompanionVoiceIndicatorContract.harmonicTraceMinimumSize }
        /// Explicit muted glyph at EVERY size (port caution 2): on the badge, or under the bars when compact.
        var mutedGlyphCenter: CGPoint {
            if showsBadge {
                return CGPoint(x: badgeCenter.x + (badgeRadius * 0.74).rounded(), y: badgeCenter.y + (badgeRadius * 0.72).rounded())
            }
            return CGPoint(x: half, y: half + half * 0.30)
        }
        var mutedGlyphRadius: Double { max(7, (7.5 * scale * 1.6).rounded()) }
    }

    /// Production harmonic geometry, also used to assert continuity and the full muted baseline.
    static func harmonicTrace(size: Double, engine e: CompanionVoiceIndicatorEngine, input: CompanionVoiceIndicatorInput) -> [CGPoint] {
        let l = Layout(size: size)
        guard l.showsHarmonicTrace else { return [] }
        let barW = max(3, (6.5 * max(l.scale, 0.6)).rounded())
        let gap = max(3, (6.5 * max(l.scale, 0.6)).rounded())
        let span = Double(l.barCount) * barW + Double(l.barCount - 1) * gap + 24 * l.scale
        let cy = l.half + max(18, (26 * l.scale).rounded())
        let mutedListen = input.muted && input.state == .listen
        let amp = mutedListen ? 0 : (4 + e.envFast * 18 + e.weights.think * 8) * max(l.scale, 0.55)
        return (0...36).map { k in
            let u = Double(k) / 36
            return CGPoint(x: l.half - span / 2 + u * span,
                           y: cy + sin(u * .pi * 3 - e.harmonicPhase) * amp * sin(u * .pi))
        }
    }

    static let mutedRed = CompanionVoiceRGB(hex: "#ff7b89")!

    static func draw(in ctx: CGContext, size: Double, engine e: CompanionVoiceIndicatorEngine, input: CompanionVoiceIndicatorInput,
                     field: CompanionVoiceParticleField, sprites spr: CompanionVoiceIndicatorSprites) {
        let L = Layout(size: size)
        let half = L.half, cx = half, cy = half, scale = L.scale
        let pal = spr.palette
        let (wI, wL, wT, wS) = (e.weights.idle, e.weights.listen, e.weights.think, e.weights.speak)
        let ampF = e.envFast, ampS = e.envSlow, mAmp = e.motionAmp, hc = input.highContrast
        let muteDim = 1 - e.mutedWeight * wL * CompanionVoiceIndicatorContract.mutedCoronaDim
        let maxR = half * drawExtent

        let unitR = half * 0.48
        let rScale = wI * 0.96 + wL * (0.93 - ampF * 0.025) + wT * 0.97 + wS * (1.02 + ampS * 0.05 + ampF * 0.032)
        let tiltY = 0.92 + wI * 0.03 + wL * 0.04 - wT * 0.06 + 0.02 * sin(e.visualTime * 0.7) * mAmp
        let cosYaw = cos(e.yawPhase), sinYaw = sin(e.yawPhase)
        let energy = (wI * 0.56 + wL * (0.78 + ampF * 0.34 + ampS * 0.16) + wT * 0.72 + wS * (0.94 + ampF * 0.44 + ampS * 0.24)) * muteDim

        // Pass 0: the #000000 void the palette is tuned for, as a soft disk (light mode would otherwise wash the
        // additive dust out). Opaque to 0.70, zero alpha by the extent: no square edge.
        if let void = gradient([(0, .init(r: 0, g: 0, b: 0), 1), (edgeFadeStart / drawExtent, .init(r: 0, g: 0, b: 0), 1),
                                (1, .init(r: 0, g: 0, b: 0), 0)]) {
            ctx.drawRadialGradient(void, startCenter: CGPoint(x: cx, y: cy), startRadius: 0, endCenter: CGPoint(x: cx, y: cy),
                                   endRadius: maxR, options: [])
        }

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)

        // Pass 1: ambient wash, ending at zero alpha inside the extent.
        let washR = min(maxR, half * (0.80 + wS * ampS * 0.04))
        let washAlpha = (hc ? 0.14 : 0.26) * energy
        if let wash = gradient([(0, pal.primary, 0), (0.24, pal.primary, washAlpha * 0.95), (0.48, pal.deep, washAlpha * 0.85),
                                (0.76, pal.secondary, washAlpha * 0.28), (1, pal.deep, 0)]) {
            let start = unitR * 0.56
            // CG radial gradients run from startRadius to endRadius; map the 0..1 stops across that span.
            ctx.drawRadialGradient(wash, startCenter: CGPoint(x: cx, y: cy), startRadius: start,
                                   endCenter: CGPoint(x: cx, y: cy), endRadius: washR, options: [])
        }

        // Puffs (skipped in high contrast).
        if !hc {
            let curlStrength = (0.045 + wS * (0.04 + ampF * 0.07) + wL * ampF * 0.04 + wT * 0.03) * mAmp
            for pf in field.puffs {
                let th = pf.theta0 + pf.keplerK * e.orbitPhase
                let bx = cos(th) * pf.radius * rScale, by = sin(th) * pf.radius * rScale
                let (vx, vy) = CompanionVoiceParticleField.curl(bx, by, e.fluidPhase * 0.55 + pf.seed * 2)
                let wx = bx + vx * curlStrength, wy = by + vy * curlStrength
                let rx = wx * cosYaw - wy * sinYaw, ry = (wx * sinYaw + wy * cosYaw) * tiltY
                let px = cx + rx * unitR, py = cy + ry * unitR
                let dist = hypot(px - cx, py - cy)
                let drawR = min(half * pf.radiusFraction * (0.92 + wS * ampS * 0.14), max(0, maxR - dist))
                guard drawR >= 6 * max(scale, 0.25) else { continue }
                var thinkBoost = 1.0
                if wT > 0.01 {
                    let lobe = pow(0.5 + 0.5 * cos((th - e.thinkPhase) * 2), 2.2)
                    thinkBoost = (1 - wT * 0.45) + wT * (0.35 + lobe * 1.15)
                }
                ctx.setAlpha(voiceClamp(0.22 * energy * thinkBoost, 0.03, 0.42))
                ctx.draw(pf.useSecondary ? spr.secondary : spr.deep, in: CGRect(x: px - drawR, y: py - drawR, width: drawR * 2, height: drawR * 2))
            }
        }

        // Pass 2: stratified dust (LOD keeps every layer).
        let curlAmp = (0.042 + wL * (0.025 + ampF * 0.055) + wT * 0.045 + wS * (0.045 + ampF * 0.095)) * mAmp
        let rin = CompanionVoiceParticleField.innerRadius
        for i in field.activeIndices(budget: CompanionVoiceParticleField.budget(forSize: size)) {
            let p = field.particles[i]
            let depth = max(0, p.radius - rin)
            let th = p.theta0 + p.keplerK * e.orbitPhase
            let outerGain = 0.20 + 0.80 * voiceSmoothstep(0, 0.40, depth)
            var rr = p.radius * rScale
            if wS > 0.01 { rr += wS * outerGain * (ampF * 0.085 + ampS * 0.055) * (0.55 + 0.45 * sin(th * 4 - e.visualTime * 2.2 + p.seed * tau)) }
            if wL > 0.01, p.radius < 0.94 { rr -= wL * ampF * 0.022 }
            let bx = cos(th) * rr, by = sin(th) * rr
            let layer = Double(p.layer.rawValue)
            let layerCurl = p.layer == .background ? 0.65 : p.layer == .foreground ? 1.25 : 1.0
            let (vx, vy) = CompanionVoiceParticleField.curl(bx * 0.9, by * 0.9, e.fluidPhase * 0.65 + layer * 0.45)
            let wx = bx + vx * curlAmp * layerCurl * outerGain, wy = by + vy * curlAmp * layerCurl * outerGain
            let rx = wx * cosYaw - wy * sinYaw, ry = (wx * sinYaw + wy * cosYaw) * tiltY
            let zPersp = 1 + (p.height * 0.28 + ry * 0.10)
            let px = cx + rx * unitR * zPersp, py = cy + (ry - p.height * 0.14) * unitR * zPersp
            let rNorm = hypot(px - cx, py - cy) / half
            guard rNorm < drawExtent else { continue }
            let edgeFade = 1 - voiceSmoothstep(edgeFadeStart, drawExtent, rNorm)
            var stateAlpha = 1.0
            if wL > 0.01 {
                let spoke = pow(0.5 + 0.5 * cos(th * 12), 4)
                let band = voiceSmoothstep(0.92, 1.18, p.radius) * (1 - voiceSmoothstep(1.26, 1.54, p.radius))
                stateAlpha *= 1 + wL * band * spoke * (0.55 + ampF * 0.90) * (1 - e.mutedWeight)
            }
            if wT > 0.01 {
                let d = th - e.thinkPhase
                let stream = pow(0.5 + 0.5 * cos(d * 2), 2.8), tail = pow(0.5 + 0.5 * cos(d * 2 + 0.45), 2) * 0.45
                stateAlpha *= (1 - wT * 0.56) + wT * (0.28 + stream * 1.45 + tail * 0.65)
            }
            let twinkle = 0.78 + 0.22 * sin(e.visualTime * (2.4 + p.seed * 3) + p.seed * tau)
            let rimBoost = depth < 0.05 ? 1.28 + (wS * 0.65 + wL * 0.30) * ampF : 1
            let layerAlpha = p.layer == .background ? (hc ? 0.18 : 0.32) : p.layer == .foreground ? 0.82 : 0.56
            let alpha = voiceClamp(layerAlpha * energy * stateAlpha * rimBoost * twinkle * edgeFade, 0, 0.95)
            guard alpha >= 0.015 else { continue }
            var sprite = spr.primary
            if p.tintMix < 0.25 { sprite = spr.deep }
            else if p.tintMix < 0.46 { sprite = spr.secondary }
            else if p.tintMix > 0.84, p.layer == .foreground || depth < 0.04 { sprite = spr.flare }
            let radPx = p.sizeBase * max(scale, 0.30) * (p.layer == .background ? 3.4 : p.layer == .foreground ? 2.2 : 2.5) * (0.92 + wS * ampF * 0.22)
            // Sprite bleed must stay inside the extent (the reference allowed 0.90; the contract says 0.88).
            guard rNorm * half + radPx <= maxR else { continue }
            ctx.setAlpha(alpha)
            ctx.draw(sprite, in: CGRect(x: px - radPx, y: py - radPx, width: radPx * 2, height: radPx * 2))
        }

        // Pass 3: rim, filament, approval beacon (visual only; the beacon never answers anything).
        let rimR = unitR * rin * rScale
        let rimRect = CGRect(x: cx - rimR, y: cy - rimR * tiltY, width: rimR * 2, height: rimR * 2 * tiltY)
        ctx.setAlpha(voiceClamp((0.28 + wS * (0.22 + ampF * 0.32) + wL * (0.12 + ampF * 0.20) + wT * 0.14) * muteDim, 0.14, 0.86))
        ctx.setStrokeColor(cg(pal.flare))
        ctx.setLineWidth(max(1, (hc ? 2.2 : 1.4) * scale))
        ctx.strokeEllipse(in: rimRect)
        let unmutedListen = wL * (1 - e.mutedWeight)
        if wS + unmutedListen > 0.05 {
            ctx.setAlpha(voiceClamp((wS * (0.16 + ampF * 0.26) + unmutedListen * (0.10 + ampF * 0.16)) * (hc ? 1.3 : 1), 0, 0.55))
            ctx.setStrokeColor(cg(pal.primary))
            ctx.setLineWidth(max(1, 1.2 * scale))
            let path = CGMutablePath()
            for s in 0...72 {
                let a = Double(s) / 72 * tau
                let wob = (0.025 + ampF * 0.055) * mAmp * (sin(a * 3 + e.visualTime * 1.4) * 0.65 + cos(a * 5 - e.visualTime * 2.1) * 0.35)
                let r = rimR * (1.07 + wS * ampS * 0.06 + wob)
                let pt = CGPoint(x: cx + cos(a) * r, y: cy + sin(a) * r * tiltY)
                if s == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
            ctx.addPath(path); ctx.strokePath()
        }
        if e.approvalWeight > 0.01 {
            let pulse = 0.5 + 0.5 * sin(e.pulsePhase)
            let beaconR = rimR * (1.26 + pulse * 0.07 * mAmp)
            ctx.setAlpha(e.approvalWeight * (0.45 + 0.45 * pulse))
            ctx.setStrokeColor(cg(pal.attention))
            ctx.setLineWidth(max(1.5, (2.2 + pulse) * scale))
            ctx.setLineDash(phase: 0, lengths: [max(4, 14 * scale), max(3, 10 * scale)])
            ctx.saveGState()
            ctx.translateBy(x: cx, y: cy); ctx.rotate(by: e.yawPhase * 0.5)
            ctx.strokeEllipse(in: CGRect(x: -beaconR, y: -beaconR * tiltY, width: beaconR * 2, height: beaconR * 2 * tiltY))
            ctx.restoreGState()
            ctx.setLineDash(phase: 0, lengths: [])
        }
        ctx.restoreGState()

        // Pass 4: dark sanctuary, badge ring, muted glyph, waveform.
        ctx.saveGState()
        ctx.setBlendMode(.normal)
        if let core = gradient([(0, .init(r: 0, g: 0, b: 0), 0.94), (0.76, .init(r: 0, g: 0, b: 0), 0.84), (1, .init(r: 0, g: 0, b: 0), 0)]) {
            ctx.saveGState()
            ctx.translateBy(x: cx, y: cy); ctx.scaleBy(x: 1, y: tiltY)
            ctx.drawRadialGradient(core, startCenter: .zero, startRadius: rimR * 0.35, endCenter: .zero, endRadius: rimR * 0.99,
                                   options: [.drawsBeforeStartLocation])
            ctx.restoreGState()
        }
        drawCore(ctx, L, e, input, pal)
        ctx.restoreGState()
    }

    private static func drawCore(_ ctx: CGContext, _ L: Layout, _ e: CompanionVoiceIndicatorEngine,
                                 _ input: CompanionVoiceIndicatorInput, _ pal: CompanionVoiceIndicatorPalette) {
        let (wI, wL, wT, wS) = (e.weights.idle, e.weights.listen, e.weights.think, e.weights.speak)
        let cx = L.half, cy = L.half, scale = L.scale
        let mutedShown = input.muted

        if L.showsBadge {
            let r = L.badgeRadius, c = L.badgeCenter
            ctx.setFillColor(CGColor(srgbRed: 0.027, green: 0.043, blue: 0.063, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            ctx.setStrokeColor(cg(e.approvalWeight > 0.4 ? pal.attention : wS > 0.4 ? pal.flare : pal.primary))
            ctx.setLineWidth(max(1.2, (input.highContrast ? 2.2 : 1.6) * scale))
            // Stroke slightly outside so the SwiftUI picture overlay (radius r) never hides the ring.
            ctx.strokeEllipse(in: CGRect(x: c.x - r - 1, y: c.y - r - 1, width: r * 2 + 2, height: r * 2 + 2))
        }

        // Waveform.
        let compact = L.isCompact
        let count = L.barCount, startIndex = compact ? 1 : 0
        let waveCy = compact ? cy - L.half * 0.04 : cy + max(18, (26 * scale).rounded())
        let barW = max(3, ((compact ? 4.5 : 6.5) * max(scale, 0.6)).rounded())
        let gap = max(3, ((compact ? 4 : 6.5) * max(scale, 0.6)).rounded())
        let totalW = Double(count) * barW + Double(count - 1) * gap
        let startX = cx - totalW / 2
        let maxH = (compact ? 36 : 64) * max(scale, 0.55)
        if L.showsHarmonicTrace {
            ctx.setStrokeColor(cg(pal.secondary))
            ctx.setAlpha(voiceClamp(0.24 + wS * 0.24 + wT * 0.28 + wL * 0.16, 0.15, 0.55) * (1 - 0.5 * e.mutedWeight * wL))
            ctx.setLineWidth(max(1.2, 1.5 * scale))
            let path = CGMutablePath()
            for (k, pt) in harmonicTrace(size: L.size, engine: e, input: input).enumerated() {
                if k == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            ctx.addPath(path); ctx.strokePath()
        }
        let mutedListen = input.muted && input.state == .listen
        let flat = wI > 0.65 || mutedListen
        for j in 0..<count {
            let idx = startIndex + j
            let h = max(barW, (mutedListen ? CompanionVoiceIndicatorEngine.mutedBaseline : e.bars[idx]) * maxH)
            let rect = CGRect(x: startX + Double(j) * (barW + gap), y: waveCy - h / 2, width: barW, height: h)
            let path = CGPath(roundedRect: rect, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil)
            ctx.setAlpha((wI > 0.65 ? 0.72 : 0.96) * (1 - 0.35 * e.mutedWeight * wL))
            if flat {
                ctx.setFillColor(cg(pal.primary)); ctx.addPath(path); ctx.fillPath()
            } else if let g = gradient([(0, pal.flare, 1), (0.5, pal.primary, 1), (1, pal.flare, 1)]) {
                ctx.saveGState(); ctx.addPath(path); ctx.clip()
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: waveCy - maxH * 0.55), end: CGPoint(x: 0, y: waveCy + maxH * 0.55), options: [])
                ctx.restoreGState()
            }
            if input.highContrast {
                ctx.setStrokeColor(cg(pal.flare)); ctx.setLineWidth(max(1, 1.2 * scale)); ctx.addPath(path); ctx.strokePath()
            }
            if !compact, !mutedListen, wS > 0.25 || (wL > 0.25 && !mutedShown), e.peaks[idx] > e.bars[idx] + 0.045 {
                let py = waveCy - e.peaks[idx] * maxH / 2 - 4 * scale
                ctx.setAlpha(0.85); ctx.setFillColor(cg(pal.flare))
                ctx.addPath(CGPath(roundedRect: CGRect(x: rect.minX, y: py, width: barW, height: max(2, 2.2 * scale)),
                                   cornerWidth: 1, cornerHeight: 1, transform: nil))
                ctx.fillPath()
            }
        }

        // Muted glyph: explicit, at every size, driven by the input (not a faded weight) so it's never ambiguous.
        if mutedShown {
            let c = L.mutedGlyphCenter, r = L.mutedGlyphRadius
            ctx.setAlpha(1)
            ctx.setFillColor(CGColor(srgbRed: 0.039, green: 0.051, blue: 0.071, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            ctx.setStrokeColor(cg(mutedRed)); ctx.setLineWidth(max(1.4, 1.8 * scale))
            ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            ctx.move(to: CGPoint(x: c.x - r * 0.52, y: c.y - r * 0.52))
            ctx.addLine(to: CGPoint(x: c.x + r * 0.52, y: c.y + r * 0.52))
            ctx.strokePath()
        }
    }

    static func cg(_ c: CompanionVoiceRGB, _ a: Double = 1) -> CGColor { CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: a) }

    private static func gradient(_ stops: [(Double, CompanionVoiceRGB, Double)]) -> CGGradient? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGGradient(colorsSpace: space, colors: stops.map { cg($0.1, $0.2) } as CFArray, locations: stops.map { CGFloat($0.0) })
    }

    /// Downsamples a local image to the 48×48 RGBA8 buffer the palette extractor reads. In memory only.
    static func paletteSample(_ image: CGImage) -> [UInt8]? {
        let side = CompanionVoiceIndicatorPalette.sampleSide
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

    /// Renders one frame into a transparent RGBA bitmap (tests and diagnostics). y-down, 1 px per point.
    static func renderBitmap(size: Int, engine: CompanionVoiceIndicatorEngine, input: CompanionVoiceIndicatorInput,
                             field: CompanionVoiceParticleField, sprites: CompanionVoiceIndicatorSprites) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let ok: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.translateBy(x: 0, y: CGFloat(size)); ctx.scaleBy(x: 1, y: -1)
            draw(in: ctx, size: Double(size), engine: engine, input: input, field: field, sprites: sprites)
            return true
        }
        return ok ? bytes : nil
    }
}
#endif
