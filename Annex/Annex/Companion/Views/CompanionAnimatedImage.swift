import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Decodes multi-frame GIFs into a bounded, downsampled animated `UIImage` (#1031).
/// Every other image, and any GIF over the bounds, returns nil so callers keep their still-frame decode.
nonisolated enum CompanionAnimatedImage {
    /// Decoded pixels for all frames of one image stay within this budget.
    static let maximumDecodedBytes = 24 * 1024 * 1024
    static let maximumFrames = 240
    /// Frames are never downsampled below this long edge to fit the budget; past it the GIF stays still.
    static let minimumPixelLength = 96
    /// Browsers treat GIF delays under 20 ms as 100 ms; so does Go.
    static let minimumDelay = 0.02, defaultDelay = 0.1
    /// Timing uses the GIF's own 10 ms granularity; frames are repeated (sharing pixels) to keep it exact.
    static let tick = 0.01
    static let maximumTimelineFrames = 1_200

    static func isAnimated(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, UTType(type)?.conforms(to: .gif) == true else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    static func decode(_ data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, UTType(type)?.conforms(to: .gif) == true,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1, count <= maximumFrames,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64 * 1024 * 1024 / height else { return nil }
        // Fit every frame into the budget by shrinking the long edge, never below the minimum.
        let longEdge = max(width, height)
        var length = min(maxPixelSize, longEdge)
        let scaledBytes = { (length: Int) -> Int in
            let scale = Double(length) / Double(longEdge)
            return Int((Double(width) * scale).rounded(.up)) * Int((Double(height) * scale).rounded(.up)) * 4 * count
        }
        while scaledBytes(length) > maximumDecodedBytes, length > minimumPixelLength { length = max(minimumPixelLength, length * 3 / 4) }
        guard scaledBytes(length) <= maximumDecodedBytes else { return nil }
        var frames: [UIImage] = []
        var delays: [Double] = []
        for index in 0..<count {
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: length
            ] as CFDictionary) else { return nil }
            frames.append(UIImage(cgImage: frame))
            delays.append(delay(source, at: index))
        }
        let total = delays.reduce(0, +)
        if Set(delays.map { Int(($0 / tick).rounded()) }).count == 1 { return UIImage.animatedImage(with: frames, duration: total) }
        // UIImage plays frames at one uniform rate; repeat frames on a 10 ms timeline for exact delays.
        var timeline: [UIImage] = []
        for (frame, delay) in zip(frames, delays) {
            let repeats = max(1, Int((delay / tick).rounded()))
            timeline.append(contentsOf: repeatElement(frame, count: repeats))
        }
        if timeline.count > maximumTimelineFrames { timeline = frames }
        return UIImage.animatedImage(with: timeline, duration: total)
    }

    static func delay(_ source: CGImageSource, at index: Int) -> Double {
        let gif = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let value = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double).flatMap { $0 > 0 ? $0 : nil }
            ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? defaultDelay
        return value < minimumDelay ? defaultDelay : value
    }
}

/// Whether an animated image may advance. Reduce Motion always shows the still first frame.
nonisolated enum CompanionAnimationPolicy {
    static func plays(visible: Bool, reduceMotion: Bool) -> Bool { visible && !reduceMotion }
}

/// Shows a decoded image. Animated GIFs advance only while visible, in a window, with the app in the
/// foreground and Reduce Motion off; otherwise they hold a frame. Still images render as before.
struct CompanionDecodedImage: View {
    let image: UIImage
    var contentMode: ContentMode = .fit
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = true

    var body: some View {
        if let frames = image.images, frames.count > 1 {
            CompanionAnimatedImageView(image: image, playing: CompanionAnimationPolicy.plays(visible: visible, reduceMotion: reduceMotion),
                                       contentMode: contentMode)
                .aspectRatio(image.size, contentMode: contentMode)
                .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
                .accessibilityAddTraits(.isImage)
                .accessibilityValue(reduceMotion ? "Animated image, still for Reduce Motion" : "Animated image")
        } else {
            Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
        }
    }
}

struct CompanionAnimatedImageView: UIViewRepresentable {
    let image: UIImage
    var playing: Bool
    var contentMode: ContentMode = .fit
    func makeUIView(context: Context) -> CompanionAnimatedImageUIView { CompanionAnimatedImageUIView() }
    func updateUIView(_ view: CompanionAnimatedImageUIView, context: Context) {
        view.configure(image: image, playing: playing, fill: contentMode == .fill)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompanionAnimatedImageUIView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? image.size.width, height: proposal.height ?? image.size.height)
    }
    static func dismantleUIView(_ view: CompanionAnimatedImageUIView, coordinator: ()) { view.stop() }
}

/// Advances the frames of one animated UIImage with a display link that runs only while it may play:
/// requested by SwiftUI, attached to a window, scene not in the background, Reduce Motion off.
final class CompanionAnimatedImageUIView: UIView {
    private let imageView = UIImageView()
    private var source: UIImage?
    private var frames: [UIImage] = []
    private var frameDuration: CFTimeInterval = CompanionAnimatedImage.defaultDelay
    private var requested = false
    private var link: CADisplayLink?
    private var resumedAt: CFTimeInterval = 0
    private var elapsed: CFTimeInterval = 0
    private(set) var frameIndex = 0
    var isPlaying: Bool { link != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.frame = bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.clipsToBounds = true
        imageView.isAccessibilityElement = false
        addSubview(imageView)
        clipsToBounds = true
        for name in [UIScene.didEnterBackgroundNotification, UIScene.willEnterForegroundNotification,
                     UIAccessibility.reduceMotionStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: name, object: nil)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(image: UIImage, playing: Bool, fill: Bool) {
        imageView.contentMode = fill ? .scaleAspectFill : .scaleAspectFit
        if image !== source {
            stop()
            source = image
            frames = image.images ?? [image]
            frameDuration = frames.count > 1 ? max(0.01, image.duration / Double(frames.count)) : 0
            elapsed = 0; frameIndex = 0
            imageView.image = frames.first
        }
        requested = playing
        update()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        update()
    }

    @objc private func environmentChanged() { update() }

    private var mayPlay: Bool {
        requested && frames.count > 1 && window != nil && !UIAccessibility.isReduceMotionEnabled
            && window?.windowScene?.activationState != .background
    }

    private func update() {
        if UIAccessibility.isReduceMotionEnabled, frames.count > 1, frameIndex != 0 {
            elapsed = 0; frameIndex = 0; imageView.image = frames.first
        }
        if mayPlay, link == nil {
            let link = CADisplayLink(target: CompanionAnimatedImageTarget(view: self), selector: #selector(CompanionAnimatedImageTarget.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 30, preferred: Float(min(30, max(8, 1 / frameDuration))))
            resumedAt = CACurrentMediaTime()
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !mayPlay, link != nil {
            stop()
        }
    }

    /// Pauses on the current frame and releases the display link.
    func stop() {
        guard let link else { return }
        elapsed += max(0, CACurrentMediaTime() - resumedAt)
        link.invalidate()
        self.link = nil
    }

    fileprivate func advance(_ timestamp: CFTimeInterval) {
        guard frames.count > 1, frameDuration > 0 else { return }
        let index = Int((elapsed + (timestamp - resumedAt)) / frameDuration) % frames.count
        guard index != frameIndex, index >= 0 else { return }
        frameIndex = index
        imageView.image = frames[index]
    }
}

/// Display-link target: only a weak view pointer, so the run loop never retains the view.
final class CompanionAnimatedImageTarget: NSObject {
    private weak var view: CompanionAnimatedImageUIView?
    init(view: CompanionAnimatedImageUIView) { self.view = view }
    // Weak storage only; releasing it cannot destroy the view. Reviewed in isolated-deinit.md.
    nonisolated deinit {}
    @objc func tick(_ link: CADisplayLink) {
        guard let view else { link.invalidate(); return }
        view.advance(link.timestamp)
    }
}
