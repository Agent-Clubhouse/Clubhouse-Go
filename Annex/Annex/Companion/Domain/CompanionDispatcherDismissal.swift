import Foundation

struct CompanionDispatcherDismissal: Equatable {
    var progress: CGFloat
    var shouldClose: Bool

    /// Keep ordinary transcript scrolling out of dismissal. Only the back edge or top header owns the drag.
    static func drag(start: CGPoint, translation: CGSize, predicted: CGSize, size: CGSize) -> Self? {
        guard size.width > 0, size.height > 0 else { return nil }
        let distance: CGFloat, expected: CGFloat, extent: CGFloat
        if start.x <= 24, translation.width > abs(translation.height) {
            distance = translation.width; expected = predicted.width; extent = size.width
        } else if start.y <= 124, translation.height > abs(translation.width) {
            distance = translation.height; expected = predicted.height; extent = size.height
        } else { return nil }
        return .init(progress: min(0.95, max(0, distance / extent)),
                     shouldClose: distance >= max(80, extent * 0.22) || expected >= max(160, extent * 0.4))
    }
}
