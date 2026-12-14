import Foundation

nonisolated enum CompanionVoiceIndicatorBadgeImage {
    static func load(icon: CompanionIconReference, points: Double, store: CompanionIconStore = .shared) async -> CompanionIconImage? {
        await store.cachedImage(for: icon, points: points)
    }
}
