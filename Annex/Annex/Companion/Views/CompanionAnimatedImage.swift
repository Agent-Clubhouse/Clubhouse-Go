import SwiftUI
import UIKit
import ImageIO
import ObjectiveC
import UniformTypeIdentifiers

/// Decodes multi-frame GIFs into a bounded, downsampled animated `UIImage` (#1031).
/// Every other image returns nil so callers keep their still-frame decode. A GIF over the bounds also
/// returns nil, and callers mark their still with `still(_:from:)` so the UI says it isn't animated.
nonisolated enum CompanionAnimatedImage {
    /// Decoded pixels for all composited frames we keep (width × height × 4 × frames) stay within this budget.
    static let maximumDecodedBytes = 24 * 1024 * 1024
    static let maximumFrames = 240
    /// ImageIO composites each frame on one transient full-size canvas; cap that canvas (64 MiB at 4 bytes/pixel).
    static let maximumCanvasPixels = 4096 * 4096
    /// Frames are never downsampled below this long edge to fit the budget; past it the GIF stays still.
    static let minimumPixelLength = 96
    /// Like WebKit and Chromium, a delay of 0 or under 11 ms plays as 100 ms.
    static let minimumDelay = 0.011, defaultDelay = 0.1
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
              width > 0, height > 0, width <= maximumCanvasPixels / height else { return nil }
        // Fit every frame into the budget by shrinking the long edge, never below the minimum.
        let longEdge = max(width, height)
        var length = min(maxPixelSize, longEdge)
        let scaledBytes = { (length: Int) -> Int in
            let scale = Double(length) / Double(longEdge)
            return Int((Double(width) * scale).rounded(.up)) * Int((Double(height) * scale).rounded(.up)) * 4 * count
        }
        while scaledBytes(length) > maximumDecodedBytes, length > minimumPixelLength { length = max(minimumPixelLength, length * 3 / 4) }
        guard scaledBytes(length) <= maximumDecodedBytes else { return nil }
        // ImageIO returns each GIF frame composited onto the canvas with the previous frames' disposal applied.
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
        let image: UIImage?
        if Set(delays.map { Int(($0 / tick).rounded()) }).count == 1 {
            image = UIImage.animatedImage(with: frames, duration: total)
        } else {
            // UIImage plays frames at one uniform rate; repeat frames on a 10 ms timeline for exact delays.
            var timeline: [UIImage] = []
            for (frame, delay) in zip(frames, delays) {
                timeline.append(contentsOf: repeatElement(frame, count: max(1, Int((delay / tick).rounded()))))
            }
            image = UIImage.animatedImage(with: timeline.count > maximumTimelineFrames ? frames : timeline, duration: total)
        }
        image?.companionAnimationPlays = plays(source)
        return image
    }

    /// A still decode of image bytes; flagged when the bytes are an animated GIF that couldn't animate within bounds.
    static func still(_ image: CGImage, from data: Data) -> UIImage {
        let still = UIImage(cgImage: image)
        if isAnimated(data) { still.companionAnimationOmitted = true }
        return still
    }

    static func delay(_ source: CGImageSource, at index: Int) -> Double {
        let gif = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let value = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? defaultDelay
        return value < minimumDelay ? defaultDelay : value
    }

    /// Total plays, nil for endless. Like WebKit and Chromium: no loop extension plays once;
    /// Netscape loop count 0 loops forever; loop count N repeats N times after the first play.
    /// Observed on iOS (R3b): ImageIO already reports the total plays (absent → 1, N → N + 1).
    static func plays(_ source: CGImageSource) -> Int? {
        let gif = (CGImageSourceCopyProperties(source, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        guard let loops = gif?[kCGImagePropertyGIFLoopCount] as? Int else { return 1 }
        return loops == 0 ? nil : max(1, loops)
    }

    /// Copy keeps the original GIF bytes for an animated GIF, as Save/Share already export them; still images copy pixels.
    static func pasteboardGIF(for image: UIImage, original: Data?) -> Data? {
        guard image.images != nil || image.companionAnimationOmitted, let original, isAnimated(original) else { return nil }
        return original
    }
}

nonisolated(unsafe) private let companionPlaysKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
nonisolated(unsafe) private let companionOmittedKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

extension UIImage {
    /// Total plays of an animated GIF decode, nil for endless.
    nonisolated var companionAnimationPlays: Int? {
        get { (objc_getAssociatedObject(self, companionPlaysKey) as? NSNumber)?.intValue }
        set { objc_setAssociatedObject(self, companionPlaysKey, newValue.map { NSNumber(value: $0) }, .OBJC_ASSOCIATION_RETAIN) }
    }
    /// A still standing in for an animated GIF that is too large to animate on this device.
    nonisolated var companionAnimationOmitted: Bool {
        get { (objc_getAssociatedObject(self, companionOmittedKey) as? NSNumber)?.boolValue ?? false }
        set { objc_setAssociatedObject(self, companionOmittedKey, newValue ? NSNumber(value: true) : nil, .OBJC_ASSOCIATION_RETAIN) }
    }
}

/// Whether an animated image may advance. Reduce Motion always shows the still first frame.
nonisolated enum CompanionAnimationPolicy {
    static func plays(visible: Bool, reduceMotion: Bool) -> Bool { visible && !reduceMotion }
    static let omittedDescription = "Animated GIF shown as a still frame because it is too large to animate on this device"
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
                                       reduceMotion: reduceMotion, contentMode: contentMode)
                .aspectRatio(image.size, contentMode: contentMode)
                .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
                .accessibilityAddTraits(.isImage)
                .accessibilityValue(reduceMotion ? "Animated image, still for Reduce Motion" : "Animated image")
        } else if image.companionAnimationOmitted {
            Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
                .overlay(alignment: .bottomLeading) {
                    Label("Not animated", systemImage: "pause.circle")
                        .font(.caption2).padding(.horizontal, 4).padding(.vertical, 2)
                        .background(.thinMaterial, in: Capsule()).padding(4)
                        .accessibilityHidden(true)
                }
                .accessibilityValue(CompanionAnimationPolicy.omittedDescription)
        } else {
            Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
        }
    }
}

struct CompanionAnimatedImageView: UIViewRepresentable {
    let image: UIImage
    var playing: Bool
    var reduceMotion = false
    var contentMode: ContentMode = .fit
    func makeUIView(context: Context) -> CompanionAnimatedImageUIView { CompanionAnimatedImageUIView(frame: .zero, notifications: .default) }
    func updateUIView(_ view: CompanionAnimatedImageUIView, context: Context) {
        view.configure(image: image, playing: playing, reduceMotion: reduceMotion, fill: contentMode == .fill)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompanionAnimatedImageUIView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? image.size.width, height: proposal.height ?? image.size.height)
    }
    static func dismantleUIView(_ view: CompanionAnimatedImageUIView, coordinator: ()) { view.stop() }
}

/// Advances the frames of one animated UIImage with a display link that exists only while it may play:
/// requested by SwiftUI, attached to a window, its scene not in the background, Reduce Motion off, and
/// plays remaining. Otherwise no timer or display link runs.
final class CompanionAnimatedImageUIView: UIView {
    private let imageView = UIImageView()
    private let notifications: NotificationCenter
    private var source: UIImage?
    private var frames: [UIImage] = []
    private var frameDuration: CFTimeInterval = CompanionAnimatedImage.defaultDelay
    private var plays: Int?
    private var requested = false
    private var reduceMotion = false
    private var backgrounded = false
    private var finished = false
    private var link: CADisplayLink?
    private var resumedAt: CFTimeInterval = 0
    private var elapsed: CFTimeInterval = 0
    private(set) var frameIndex = 0
    var isPlaying: Bool { link != nil }
    var isFinished: Bool { finished }

    init(frame: CGRect, notifications: NotificationCenter) {
        self.notifications = notifications
        super.init(frame: frame)
        imageView.frame = bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.clipsToBounds = true
        imageView.isAccessibilityElement = false
        addSubview(imageView)
        clipsToBounds = true
        notifications.addObserver(self, selector: #selector(sceneDidEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        notifications.addObserver(self, selector: #selector(sceneWillEnterForeground(_:)), name: UIScene.willEnterForegroundNotification, object: nil)
        notifications.addObserver(self, selector: #selector(environmentChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }
    override convenience init(frame: CGRect) { self.init(frame: frame, notifications: .default) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(image: UIImage, playing: Bool, reduceMotion: Bool = false, fill: Bool) {
        imageView.contentMode = fill ? .scaleAspectFill : .scaleAspectFit
        if image !== source {
            stop()
            source = image
            frames = image.images ?? [image]
            frameDuration = frames.count > 1 ? max(0.01, image.duration / Double(frames.count)) : 0
            plays = image.companionAnimationPlays
            elapsed = 0; frameIndex = 0; finished = false
            imageView.image = frames.first
        }
        requested = playing
        self.reduceMotion = reduceMotion
        update()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        backgrounded = window?.windowScene?.activationState == .background
        update()
    }

    @objc private func sceneDidEnterBackground(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        backgrounded = true; update()
    }
    @objc private func sceneWillEnterForeground(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        backgrounded = false; update()
    }
    @objc private func environmentChanged() { update() }

    private var stillForReduceMotion: Bool { reduceMotion || UIAccessibility.isReduceMotionEnabled }

    private var mayPlay: Bool {
        requested && frames.count > 1 && window != nil && !backgrounded && !stillForReduceMotion && !finished
    }

    private func update() {
        if stillForReduceMotion, frames.count > 1 {
            stop()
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
        let position = Int((elapsed + (timestamp - resumedAt)) / frameDuration)
        if let plays, position >= plays * frames.count {
            // A finite loop count ends on the last frame and releases the display link.
            finished = true
            frameIndex = frames.count - 1
            imageView.image = frames.last
            stop()
            return
        }
        let index = position % frames.count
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
