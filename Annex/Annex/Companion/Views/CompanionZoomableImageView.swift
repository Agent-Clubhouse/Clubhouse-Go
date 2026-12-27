import SwiftUI
import UIKit
import WebKit

/// Native `UIScrollView`-backed image viewer with smooth pinch-to-zoom, double-tap zoom-to-point/reset,
/// inertial pan, adaptive checkerboard transparency backdrop, and full animated-GIF playback support.
struct CompanionZoomableImageView: UIViewRepresentable {
    let image: UIImage?
    var svg: Data? = nil
    var inGallery = false
    let pixelSize: CGSize?
    let showsCheckerboard: Bool
    let imageAccessibilityLabel: String
    let resetToken: Int
    let onZoomScaleChange: @MainActor (Double) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> Coordinator {
        Coordinator(onZoomScaleChange: onZoomScaleChange, initialResetToken: resetToken)
    }

    func makeUIView(context: Context) -> CompanionZoomableImageScrollView {
        let scrollView = CompanionZoomableImageScrollView()
        scrollView.delegate = context.coordinator
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        scrollView.configure(
            image: image,
            svg: svg,
            inGallery: inGallery,
            pixelSize: pixelSize,
            showsCheckerboard: showsCheckerboard,
            reduceMotion: reduceMotion,
            imageAccessibilityLabel: imageAccessibilityLabel
        )
        return scrollView
    }

    func updateUIView(_ scrollView: CompanionZoomableImageScrollView, context: Context) {
        context.coordinator.onZoomScaleChange = onZoomScaleChange
        let imageChanged = scrollView.configure(
            image: image,
            svg: svg,
            inGallery: inGallery,
            pixelSize: pixelSize,
            showsCheckerboard: showsCheckerboard,
            reduceMotion: reduceMotion,
            imageAccessibilityLabel: imageAccessibilityLabel
        )
        if imageChanged {
            context.coordinator.recordReportedZoom(CompanionImageZoomMath.minimumZoomScale)
        }
        if context.coordinator.lastResetToken != resetToken {
            context.coordinator.lastResetToken = resetToken
            let animated = !reduceMotion && !UIAccessibility.isReduceMotionEnabled
            // A gallery must keep its gesture lock until the reset animation
            // actually crosses the zoom threshold, including interrupted resets.
            let reportAnimation = inGallery && animated
            scrollView.isProgrammaticLayout = true
            scrollView.resetZoom(animated: animated, suppressCallbacks: !reportAnimation)
            scrollView.isProgrammaticLayout = false
            if !reportAnimation { context.coordinator.recordReportedZoom(CompanionImageZoomMath.minimumZoomScale) }
        }
    }

    static func dismantleUIView(_ scrollView: CompanionZoomableImageScrollView, coordinator: Coordinator) {
        scrollView.stopAnimation()
        scrollView.delegate = nil
        coordinator.onZoomScaleChange = nil
        coordinator.scrollView = nil
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var scrollView: CompanionZoomableImageScrollView?
        var onZoomScaleChange: (@MainActor (Double) -> Void)?
        var lastResetToken: Int
        private var lastReportedZoom: Double = CompanionImageZoomMath.minimumZoomScale

        init(onZoomScaleChange: @escaping @MainActor (Double) -> Void, initialResetToken: Int) {
            self.onZoomScaleChange = onZoomScaleChange
            self.lastResetToken = initialResetToken
            super.init()
        }

        func recordReportedZoom(_ scale: Double) {
            lastReportedZoom = scale
        }

        func reportZoomIfNeeded(_ scale: Double) {
            let clamped = max(CompanionImageZoomMath.minimumZoomScale, scale)
            let wasZoomed = lastReportedZoom > CompanionImageZoomMath.zoomedThreshold
            let isZoomed = clamped > CompanionImageZoomMath.zoomedThreshold
            let hadBadge = lastReportedZoom >= CompanionImageZoomMath.doubleTapResetThreshold
            let hasBadge = clamped >= CompanionImageZoomMath.doubleTapResetThreshold
            guard wasZoomed != isZoomed || hadBadge != hasBadge || abs(clamped - lastReportedZoom) >= 0.02 else { return }
            lastReportedZoom = clamped
            onZoomScaleChange?(clamped)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? CompanionZoomableImageScrollView)?.contentView
        }

        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            (scrollView as? CompanionZoomableImageScrollView)?.clearResetCallbackSuppression()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let zoomView = scrollView as? CompanionZoomableImageScrollView else { return }
            zoomView.updateCentering()
            guard !zoomView.isProgrammaticLayout else { return }
            if zoomView.isSuppressingResetZoomCallbacks {
                if Double(zoomView.zoomScale) <= CompanionImageZoomMath.zoomedThreshold {
                    zoomView.clearResetCallbackSuppression()
                }
                return
            }
            reportZoomIfNeeded(Double(zoomView.zoomScale))
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            guard let zoomView = scrollView as? CompanionZoomableImageScrollView else { return }
            zoomView.clearResetCallbackSuppression()
            zoomView.flushPendingViewportRelayoutIfNeeded()
            zoomView.updateCentering()
            guard !zoomView.isProgrammaticLayout else { return }
            reportZoomIfNeeded(Double(zoomView.zoomScale))
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            scrollView.clearResetCallbackSuppression()
            let tapPoint = recognizer.location(in: scrollView.contentView)
            let result = CompanionImageZoomMath.doubleTapZoomRect(
                tapPointInContent: tapPoint,
                contentSize: scrollView.contentView.bounds.size,
                viewportSize: scrollView.bounds.size,
                currentZoom: Double(scrollView.zoomScale),
                maxZoom: Double(scrollView.maximumZoomScale)
            )
            let animated = !scrollView.prefersReducedMotion && !UIAccessibility.isReduceMotionEnabled
            if result.targetZoom <= CompanionImageZoomMath.minimumZoomScale {
                scrollView.resetZoom(animated: animated)
            } else {
                scrollView.zoom(to: result.rect, animated: animated)
            }
            if !animated {
                scrollView.updateCentering()
                reportZoomIfNeeded(Double(scrollView.zoomScale))
            }
        }
    }
}

/// Custom `UIScrollView` managing aspect-fit image sizing, crisp unscaled checkerboard backdrop,
/// animated GIF playback, and smooth sheet-dismiss coordination at `1.0×`.
final class CompanionZoomableImageScrollView: UIScrollView {
    let contentView = UIView()
    private let backdropView = UIView()
    private let staticImageView = UIImageView()
    private var animatedImageView: CompanionAnimatedImageUIView?

    private var svgView: WKWebView?
    private var svgBytes: Data?
    private var inGallery = false
    private var currentImage: UIImage?
    private var metadataPixelSize: CGSize?
    private var showsCheckerboard = false
    private(set) var prefersReducedMotion = false
    private var lastViewportSize: CGSize = .zero
    private var pendingViewportRelayout = false
    private(set) var isSuppressingResetZoomCallbacks = false
    var isProgrammaticLayout = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bouncesZoom = true
        bounces = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        decelerationRate = .normal
        contentInsetAdjustmentBehavior = .never
        minimumZoomScale = CompanionImageZoomMath.minimumZoomScale
        maximumZoomScale = CompanionImageZoomMath.baseMaximumZoomScale
        backgroundColor = .clear
        isAccessibilityElement = false

        backdropView.isUserInteractionEnabled = false
        backdropView.isAccessibilityElement = false
        backdropView.isHidden = true
        backdropView.clipsToBounds = true
        addSubview(backdropView)

        contentView.backgroundColor = .clear
        contentView.isUserInteractionEnabled = true
        contentView.isAccessibilityElement = false
        addSubview(contentView)

        staticImageView.contentMode = .scaleAspectFit
        staticImageView.clipsToBounds = true
        staticImageView.isUserInteractionEnabled = true
        staticImageView.frame = contentView.bounds
        staticImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(staticImageView)

        refreshCheckerboardPattern()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (self: Self, _) in
            self.refreshCheckerboardPattern()
            self.updateMaximumZoomScale()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            refreshCheckerboardPattern()
            updateMaximumZoomScale()
        }
    }

    // At fit, leave one-finger drags to the pager or the sheet. The pinch
    // recognizer stays enabled and zoomed pans belong entirely to this view.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if inGallery, gestureRecognizer === panGestureRecognizer,
           panGestureRecognizer.numberOfTouches < 2, !isZooming,
           Double(zoomScale) <= CompanionImageZoomMath.zoomedThreshold { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    /// Returns `true` when the displayed `UIImage` instance changed and zoom was reset to `1.0×`.
    @discardableResult
    func configure(
        image: UIImage?,
        svg: Data? = nil,
        inGallery: Bool = false,
        pixelSize: CGSize?,
        showsCheckerboard: Bool,
        reduceMotion: Bool,
        imageAccessibilityLabel: String
    ) -> Bool {
        let imageChanged = currentImage !== image || svgBytes != svg
        self.inGallery = inGallery
        currentImage = image
        svgBytes = svg
        metadataPixelSize = pixelSize
        self.showsCheckerboard = showsCheckerboard
        prefersReducedMotion = reduceMotion
        backdropView.isHidden = !showsCheckerboard
        accessibilityLabel = imageAccessibilityLabel

        if let svg {
            // Same sandboxed, non-scriptable image as the standalone preview.
            // Only the outer zoom view handles touches, never WebKit's scroller.
            if imageChanged {
                let web = svgView ?? CompanionSVGImage.makeWebView()
                web.frame = contentView.bounds
                web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                web.isUserInteractionEnabled = false
                web.accessibilityElementsHidden = true
                contentView.addSubview(web)
                CompanionSVGImage.load(svg, in: web)
                svgView = web
            }
        } else {
            svgView?.removeFromSuperview()
            svgView = nil
        }
        contentView.isAccessibilityElement = svg != nil
        contentView.accessibilityTraits = .image
        contentView.accessibilityLabel = svg != nil ? imageAccessibilityLabel : nil
        if let image, (image.images?.count ?? 0) > 1 {
            staticImageView.isHidden = true
            staticImageView.image = nil
            staticImageView.isAccessibilityElement = false

            let animatedView: CompanionAnimatedImageUIView
            if let existing = animatedImageView {
                animatedView = existing
            } else {
                let created = CompanionAnimatedImageUIView(frame: contentView.bounds, notifications: .default)
                created.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                contentView.addSubview(created)
                animatedImageView = created
                animatedView = created
            }
            animatedView.configure(image: image, playing: !reduceMotion, reduceMotion: reduceMotion, fill: false)
            animatedView.isAccessibilityElement = true
            animatedView.accessibilityTraits = .image
            animatedView.accessibilityLabel = imageAccessibilityLabel
            animatedView.accessibilityValue = reduceMotion ? "Animated image, still for Reduce Motion" : "Animated image"
        } else {
            if let existing = animatedImageView {
                existing.stop()
                existing.removeFromSuperview()
                animatedImageView = nil
            }
            staticImageView.isHidden = image == nil
            staticImageView.image = image
            staticImageView.isAccessibilityElement = image != nil
            staticImageView.accessibilityTraits = .image
            staticImageView.accessibilityLabel = imageAccessibilityLabel
            staticImageView.accessibilityValue = image?.companionAnimationOmitted == true ? CompanionAnimationPolicy.omittedDescription : nil
        }

        if imageChanged {
            lastViewportSize = .zero
            pendingViewportRelayout = false
            isSuppressingResetZoomCallbacks = false
            setNeedsLayout()
            if bounds.width > 0, bounds.height > 0 {
                layoutIfNeeded()
            }
        } else {
            updateMaximumZoomScale()
            updateCentering()
        }
        return imageChanged
    }

    func resetZoom(animated: Bool, suppressCallbacks: Bool = false) {
        isSuppressingResetZoomCallbacks = suppressCallbacks && animated
        setZoomScale(CompanionImageZoomMath.minimumZoomScale, animated: animated)
        if !animated {
            isSuppressingResetZoomCallbacks = false
            updateCentering()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        }
    }

    func clearResetCallbackSuppression() {
        isSuppressingResetZoomCallbacks = false
    }

    func flushPendingViewportRelayoutIfNeeded() {
        guard pendingViewportRelayout, !isZooming, !isZoomBouncing,
              bounds.width > 0, bounds.height > 0 else { return }
        pendingViewportRelayout = false
        if bounds.size != lastViewportSize {
            relayoutForViewportChange(from: lastViewportSize, to: bounds.size)
            lastViewportSize = bounds.size
        }
        updateCentering()
    }

    func stopAnimation() {
        animatedImageView?.stop()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if bounds.size != lastViewportSize {
            if isZooming || isZoomBouncing {
                pendingViewportRelayout = true
            } else {
                pendingViewportRelayout = false
                relayoutForViewportChange(from: lastViewportSize, to: bounds.size)
                lastViewportSize = bounds.size
            }
        } else if pendingViewportRelayout && !isZooming && !isZoomBouncing {
            pendingViewportRelayout = false
        }
        updateCentering()
    }

    func updateCentering() {
        let scaledSize = contentView.frame.size
        let insets = CompanionImageZoomMath.centeredContentInsets(viewportSize: bounds.size, scaledContentSize: scaledSize)
        let targetInset = UIEdgeInsets(top: insets.vertical, left: insets.horizontal, bottom: insets.vertical, right: insets.horizontal)
        if contentInset != targetInset {
            contentInset = targetInset
        }
        backdropView.frame = contentView.frame
        bounces = Double(zoomScale) > CompanionImageZoomMath.zoomedThreshold
    }

    private var effectivePixelSize: CGSize {
        if let metadataPixelSize, metadataPixelSize.width > 0, metadataPixelSize.height > 0 {
            return metadataPixelSize
        }
        guard let image = currentImage else { return .zero }
        return CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    }

    private var aspectSourceSize: CGSize {
        guard let image = currentImage else { return .zero }
        if image.size.width > 0, image.size.height > 0 {
            return CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        }
        return effectivePixelSize
    }

    private var currentDisplayScale: Double {
        let scale = Double(traitCollection.displayScale)
        return scale > 0 ? scale : 2.0
    }

    private func updateMaximumZoomScale() {
        let fit = contentView.bounds.size
        guard fit.width > 0, fit.height > 0 else { return }
        maximumZoomScale = CompanionImageZoomMath.maximumZoomScale(
            pixelSize: effectivePixelSize,
            fitSize: fit,
            displayScale: currentDisplayScale
        )
    }

    private func relayoutForViewportChange(from oldViewport: CGSize, to newViewport: CGSize) {
        let fit = svgView == nil ? CompanionImageZoomMath.fitSize(imageSize: aspectSourceSize, viewportSize: newViewport) : newViewport
        guard fit.width > 0, fit.height > 0 else { return }

        let wasZoomed = oldViewport != .zero && Double(zoomScale) > CompanionImageZoomMath.zoomedThreshold
        var normalizedCenter: CGPoint?
        let previousZoom = zoomScale
        if wasZoomed, contentView.bounds.width > 0, contentView.bounds.height > 0 {
            let oldVisibleCenter = CGPoint(
                x: contentOffset.x + oldViewport.width / 2,
                y: contentOffset.y + oldViewport.height / 2
            )
            let inContent = convert(oldVisibleCenter, to: contentView)
            normalizedCenter = CGPoint(
                x: min(max(0, inContent.x / contentView.bounds.width), 1),
                y: min(max(0, inContent.y / contentView.bounds.height), 1)
            )
        }

        isProgrammaticLayout = true
        defer { isProgrammaticLayout = false }

        zoomScale = CompanionImageZoomMath.minimumZoomScale
        contentView.transform = .identity
        contentView.frame = CGRect(origin: .zero, size: fit)
        staticImageView.frame = contentView.bounds
        animatedImageView?.frame = contentView.bounds
        contentSize = fit
        maximumZoomScale = CompanionImageZoomMath.maximumZoomScale(
            pixelSize: effectivePixelSize,
            fitSize: fit,
            displayScale: currentDisplayScale
        )

        if let normalizedCenter {
            let restoredZoom = min(max(CompanionImageZoomMath.minimumZoomScale, previousZoom), maximumZoomScale)
            zoomScale = restoredZoom
            updateCentering()
            let targetX = normalizedCenter.x * contentView.frame.width - newViewport.width / 2
            let targetY = normalizedCenter.y * contentView.frame.height - newViewport.height / 2
            let minX = -contentInset.left
            let maxX = max(minX, contentSize.width - newViewport.width + contentInset.right)
            let minY = -contentInset.top
            let maxY = max(minY, contentSize.height - newViewport.height + contentInset.bottom)
            contentOffset = CGPoint(
                x: min(max(minX, targetX), maxX),
                y: min(max(minY, targetY), maxY)
            )
            if abs(restoredZoom - previousZoom) >= 0.01 {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    (self.delegate as? CompanionZoomableImageView.Coordinator)?.reportZoomIfNeeded(Double(self.zoomScale))
                }
            }
        } else {
            updateCentering()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        }
    }

    private func refreshCheckerboardPattern() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let lightSquare = dark ? UIColor(white: 0.17, alpha: 1.0) : UIColor(white: 0.95, alpha: 1.0)
        let darkSquare = dark ? UIColor(white: 0.11, alpha: 1.0) : UIColor(white: 0.88, alpha: 1.0)
        let square: CGFloat = 10
        let tileSize = CGSize(width: square * 2, height: square * 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, traitCollection.displayScale)
        format.opaque = true
        let tile = UIGraphicsImageRenderer(size: tileSize, format: format).image { context in
            lightSquare.setFill()
            context.fill(CGRect(origin: .zero, size: tileSize))
            darkSquare.setFill()
            context.fill(CGRect(x: square, y: 0, width: square, height: square))
            context.fill(CGRect(x: 0, y: square, width: square, height: square))
        }
        backdropView.backgroundColor = UIColor(patternImage: tile)
    }
}

/// Subtle adaptive checkerboard backdrop for transparent SVG previews.
struct CompanionCheckerboardBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    var squareSize: CGFloat = 10

    var body: some View {
        Canvas { context, size in
            let light = colorScheme == .dark ? Color(white: 0.17) : Color(white: 0.95)
            let dark = colorScheme == .dark ? Color(white: 0.11) : Color(white: 0.88)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(light))
            let columns = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            var path = Path()
            for row in 0..<rows {
                let startCol = row.isMultiple(of: 2) ? 1 : 0
                for col in stride(from: startCol, to: columns, by: 2) {
                    path.addRect(CGRect(
                        x: CGFloat(col) * squareSize,
                        y: CGFloat(row) * squareSize,
                        width: squareSize,
                        height: squareSize
                    ))
                }
            }
            context.fill(path, with: .color(dark))
        }
        .accessibilityHidden(true)
    }
}
