import Foundation
#if canImport(CoreGraphics)
// Apple SDKs declare CGRect operations here under MemberImportVisibility.
import CoreGraphics
#endif

/// All rectangles are in the same local, leading-to-trailing coordinate space.
/// The caller supplies the already inset viewport. A window can start away from
/// the hinge and the two usable sides need not have equal sizes.
nonisolated struct CompanionDuoLayout: Equatable, Sendable {
    let primary: CGRect
    let detail: CGRect?

    private static let minimumWidth: CGFloat = 300
    private static let minimumStackedHeight: CGFloat = 220

    init(safeBounds: CGRect, regularWidth: Bool, divisions: [CGRect] = [], occlusions: [CGRect] = []) {
        guard Self.valid(safeBounds), !safeBounds.isEmpty else {
            primary = .zero
            detail = nil
            return
        }
        // A flat display can report an inactive or zero-thickness crease. Keep
        // breathing room there too. Reported margins are already in the frame.
        let cuts = divisions.filter(Self.valid).map { frame in
            frame.height >= frame.width
                ? frame.insetBy(dx: -max(0, 6 - frame.width / 2), dy: 0)
                : frame.insetBy(dx: 0, dy: -max(0, 6 - frame.height / 2))
        }.filter { $0.intersects(safeBounds) }
        let obstacles = occlusions.filter(Self.valid) + cuts
        let first: CGRect
        let second: CGRect
        let stacked: Bool
        if let cut = cuts.first {
            stacked = cut.width > cut.height
            let axis: CGRectEdge = stacked ? .minYEdge : .minXEdge
            let start = stacked ? cut.minY - safeBounds.minY : cut.minX - safeBounds.minX
            let end = stacked ? cut.maxY - safeBounds.minY : cut.maxX - safeBounds.minX
            first = safeBounds.divided(atDistance: max(0, start), from: axis).slice
            second = safeBounds.divided(atDistance: end, from: axis).remainder
        } else if regularWidth && safeBounds.width >= 680 {
            // A regular, undivided window gets a bounded sidebar, leaving the
            // majority of the space to the transcript.
            stacked = false
            let width = min(400, max(320, (safeBounds.width * 0.38).rounded()))
            first = safeBounds.divided(atDistance: width, from: .minXEdge).slice
            second = safeBounds.divided(atDistance: width + 1, from: .minXEdge).remainder
        } else {
            primary = Self.available(safeBounds, avoiding: obstacles)
            detail = nil
            return
        }

        let a = Self.available(first, avoiding: obstacles)
        let b = Self.available(second, avoiding: obstacles)
        if min(a.width, b.width) >= Self.minimumWidth,
           min(a.height, b.height) >= (stacked ? Self.minimumStackedHeight : 44) {
            primary = a
            detail = b
        } else {
            // A keyboard, occlusion or window resize may leave only one usable
            // pane. Never fall back to spanning a physical division.
            primary = cuts.isEmpty ? Self.available(safeBounds, avoiding: obstacles)
                : (a.width * a.height > b.width * b.height ? a : b)
            detail = nil
        }
    }

    private static func valid(_ frame: CGRect) -> Bool {
        frame.minX.isFinite && frame.minY.isFinite && frame.maxX.isFinite && frame.maxY.isFinite
            && frame.size.width >= 0 && frame.size.height >= 0
    }

    /// Use the largest remaining edge-aligned rectangle per obstacle. In
    /// particular a camera cutout only shortens the pane underneath it.
    private static func available(_ bounds: CGRect, avoiding obstacles: [CGRect]) -> CGRect {
        obstacles.reduce(bounds) { rect, obstacle in
            let hit = rect.intersection(obstacle)
            guard !hit.isEmpty else { return rect }
            return [
                rect.divided(atDistance: hit.minX - rect.minX, from: .minXEdge).slice,
                rect.divided(atDistance: hit.maxX - rect.minX, from: .minXEdge).remainder,
                rect.divided(atDistance: hit.minY - rect.minY, from: .minYEdge).slice,
                rect.divided(atDistance: hit.maxY - rect.minY, from: .minYEdge).remainder
            ].max { $0.width * $0.height < $1.width * $1.height } ?? .zero
        }
    }
}
