import ClubhouseTransport
import SwiftUI
import UIKit
import os

/// Native child containment leaves the app's existing sheet/alert presenter in charge.
/// Known removals and store identity changes dismantle this owner; additions keep existing editors.
struct CompanionDispatcherPresentation: UIViewRepresentable {
    let makeContent: @MainActor () -> AnyView
    var contentKey: String? = nil
    var commitContent: (@MainActor () -> Void)? = nil
    var onStop: (@MainActor () -> Void)? = nil
    var warmupContent: AnyView? = nil
    var warmupKey: String? = nil
    let presented: Bool
    let reduceMotion: Bool
    let ready: Bool
    let active: Bool
    let canDismiss: Bool
    let interactionID: String?
    let close: @MainActor () -> Bool

    init(content: AnyView, contentKey: String? = nil, commitContent: (@MainActor () -> Void)? = nil,
         onStop: (@MainActor () -> Void)? = nil,
         warmupContent: AnyView? = nil, warmupKey: String? = nil,
         presented: Bool, reduceMotion: Bool, ready: Bool, active: Bool, canDismiss: Bool,
         interactionID: String?, close: @escaping @MainActor () -> Bool) {
        self.makeContent = { content }
        self.contentKey = contentKey
        self.commitContent = commitContent
        self.onStop = onStop
        self.warmupContent = warmupContent
        self.warmupKey = warmupKey
        self.presented = presented
        self.reduceMotion = reduceMotion
        self.ready = ready
        self.active = active
        self.canDismiss = canDismiss
        self.interactionID = interactionID
        self.close = close
    }

    init(makeContent: @escaping @MainActor () -> AnyView, contentKey: String? = nil, commitContent: (@MainActor () -> Void)? = nil,
         onStop: (@MainActor () -> Void)? = nil,
         warmupContent: AnyView? = nil, warmupKey: String? = nil,
         presented: Bool, reduceMotion: Bool, ready: Bool, active: Bool, canDismiss: Bool,
         interactionID: String?, close: @escaping @MainActor () -> Bool) {
        self.makeContent = makeContent
        self.contentKey = contentKey
        self.commitContent = commitContent
        self.onStop = onStop
        self.warmupContent = warmupContent
        self.warmupKey = warmupKey
        self.presented = presented
        self.reduceMotion = reduceMotion
        self.ready = ready
        self.active = active
        self.canDismiss = canDismiss
        self.interactionID = interactionID
        self.close = close
    }

    func makeCoordinator() -> CompanionDispatcherPresentationOwner { CompanionDispatcherPresentationOwner() }
    func makeUIView(context: Context) -> UIView { context.coordinator.anchor }
    func updateUIView(_ view: UIView, context: Context) {
        guard ready else { return }
        context.coordinator.update(makeContent: makeContent, contentKey: contentKey, commitContent: commitContent,
                                   onStop: onStop, presented: presented, reduceMotion: reduceMotion, active: active,
                                   canDismiss: canDismiss, interactionID: interactionID, close: close,
                                   warmupContent: warmupContent, warmupKey: warmupKey)
    }
    static func dismantleUIView(_ view: UIView, coordinator: CompanionDispatcherPresentationOwner) { coordinator.stop() }
}

@MainActor final class CompanionDispatcherPresentationOwner: NSObject {
    let anchor: UIView = {
        let view = CompanionDispatcherAnchorView(frame: .zero)
        view.isUserInteractionEnabled = false; view.accessibilityElementsHidden = true
        return view
    }()
    private let clock: AnnexClock
    private(set) var hosting: UIHostingController<AnyView>?
    private(set) var transitionKind = "crossFade"
    private var content: AnyView = AnyView(EmptyView())
    private var makeContent: (@MainActor () -> AnyView)? = nil
    private var contentKey: String? = nil
    private var hostedContentKey: String? = nil
    private var commitContent: (@MainActor () -> Void)? = nil
    private var onStop: (@MainActor () -> Void)? = nil
    private var presented = false
    private var active = true
    private var shown = false
    private var reduceMotion = false
    private var working = false
    private var disposed = false
    private var dismissalProgress: CGFloat = 0
    private var canDismiss = true
    private var interactionID: String?
    private var closeRequested: @MainActor () -> Bool = { false }
    private var pan: UIPanGestureRecognizer?
    private var gestureTarget: CompanionDispatcherPanTarget?
    private var suspendingGesture = false
    private var lastProgress: CGFloat = 0
    private var sourceRect: CGRect = .zero
    private var appearanceInFlight = false
    private var animationGeneration: UInt64 = 0
    private(set) var animator: UIViewPropertyAnimator?
    private(set) var scheduled: Task<Void, Never>?
    private weak var transitionSource: UIView?
    private(set) var warmup: Task<Void, Never>?
    private var warmupContent: AnyView?
    private var warmupKey: String?
    private var warmedKey: String?
    private var hasOpened = false

    init(clock: AnnexClock = .live) {
        self.clock = clock
        super.init()
        (anchor as? CompanionDispatcherAnchorView)?.owner = self
    }

    nonisolated deinit {
        // Keep UIKit/SwiftUI owners alive until a real MainActor task (#349), never isolated deinit.
        Task { @MainActor [anchor, hosting, content, makeContent, commitContent, onStop, animator, appearanceInFlight, pan, gestureTarget, closeRequested, scheduled, warmup, warmupContent] in
            scheduled?.cancel(); warmup?.cancel()
            onStop?()
            await CompanionDispatcherPresentationOwner.retire(hosting, animator: animator, finishAppearance: appearanceInFlight, anchor: anchor, pan: pan, target: gestureTarget)
            withExtendedLifetime((anchor, hosting, content, makeContent, commitContent, onStop, animator, pan, gestureTarget, closeRequested, scheduled, warmup, warmupContent)) {}
        }
    }

    func update(content: AnyView, contentKey: String? = nil, commitContent: (@MainActor () -> Void)? = nil, onStop: (@MainActor () -> Void)? = nil, presented: Bool, reduceMotion: Bool, active: Bool = true, canDismiss: Bool = true, interactionID: String? = nil, close: @escaping @MainActor () -> Bool = { false }, warmupContent: AnyView? = nil, warmupKey: String? = nil) {
        update(makeContent: { content }, contentKey: contentKey, commitContent: commitContent, onStop: onStop,
               presented: presented, reduceMotion: reduceMotion, active: active, canDismiss: canDismiss,
               interactionID: interactionID, close: close, warmupContent: warmupContent, warmupKey: warmupKey)
    }

    func update(makeContent: @escaping @MainActor () -> AnyView, contentKey: String? = nil, commitContent: (@MainActor () -> Void)? = nil, onStop: (@MainActor () -> Void)? = nil, presented: Bool, reduceMotion: Bool, active: Bool = true, canDismiss: Bool = true, interactionID: String? = nil, close: @escaping @MainActor () -> Bool = { false }, warmupContent: AnyView? = nil, warmupKey: String? = nil) {
        guard !disposed else { return }
        #if DEBUG
        CompanionDispatcherWarmupDiagnostics.record(stage: 0, flags: ["active": active, "presented": presented, "content": warmupContent != nil, "key": warmupKey != nil, "opened": hasOpened, "hasTask": warmup != nil, "sameKey": self.warmupKey == warmupKey, "completed": warmedKey != nil, "canDismiss": canDismiss], clock: self.clock)
        #endif
        self.makeContent = makeContent; self.contentKey = contentKey; self.commitContent = commitContent; self.onStop = onStop
        self.presented = presented; self.reduceMotion = reduceMotion; self.active = active
        self.canDismiss = canDismiss; self.closeRequested = close
        if self.interactionID != interactionID { warmedKey = nil; self.warmupKey = nil }
        if self.interactionID != interactionID || !canDismiss || !active {
            suspendingGesture = true; pan?.isEnabled = false; suspendingGesture = false
            self.dismissalProgress = 0; cancelAnimation(); lastProgress = 0
            snapToVisibility(shown)
        }
        self.interactionID = interactionID
        let newStructure = warmupKey != nil && self.warmupKey != warmupKey
        if !presented, newStructure { warmedKey = nil }
        if presented || !active || !canDismiss || warmupKey == nil || newStructure {
            warmup?.cancel(); warmup = nil
            self.warmupContent = nil
            // Keep the attempted and completed keys through suspension or a temporarily busy root.
            // The same structural opportunity is one-shot, including an aborted attempt.
        }
        if !presented, active, canDismiss, !hasOpened, let warmupContent, let warmupKey,
           self.warmupKey != warmupKey, warmedKey != warmupKey, warmup == nil {
            self.warmupContent = warmupContent; self.warmupKey = warmupKey
            warmup = Task(priority: .background) { @MainActor [weak self, clock] in
                // Let launch/catalog work and the first interaction settle. Never retain the owner across the wait.
                #if DEBUG
                CompanionDispatcherWarmupDiagnostics.record(stage: 4, flags: ["owner": self != nil, "cancelled": Task.isCancelled], clock: clock)
                #endif
                let quietSince = clock.monotonicNow()
                // Abort this opportunity on any observed interaction; never extend or repeatedly reschedule idle work
                // as reports arrive. The checks run as main-queue timer callbacks rather than suspensions of this task:
                // a resumed `.background` task re-enters the MainActor through a low-QoS executor enqueue, which
                // hosted runners delayed by up to ~1.2 s per 100 ms check and stalled while the cooperative pool was
                // busy (#1069), even with the timer itself on time. The callbacks hold the owner weakly; this
                // `.background` task is only the cancellable handle. `clock` only measures the 1.8 s of quiet.
                let timer = DispatchSource.makeTimerSource(queue: .main)
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        timer.setCancelHandler { done.resume() }
                        timer.setEventHandler { [weak self] in
                            MainActor.assumeIsolated {
                                guard let self else { timer.cancel(); return }
                                #if DEBUG
                                CompanionDispatcherWarmupDiagnostics.record(stage: 8, flags: ["quiet": self.isQuietForWarmup])
                                #endif
                                guard self.isQuietForWarmup else {
                                    #if DEBUG
                                    CompanionDispatcherWarmupDiagnostics.record(stage: 9, flags: self.quietDiagnostics)
                                    #endif
                                    timer.cancel(); self.warmup = nil; return
                                }
                                guard clock.monotonicNow() - quietSince >= 1.8 else { return }
                                timer.cancel()
                                #if DEBUG
                                CompanionDispatcherWarmupDiagnostics.record(stage: 5, flags: ["owner": true, "cancelled": false], clock: clock)
                                #endif
                                self.prepareCachedContent()
                                self.warmup = nil
                            }
                        }
                        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
                        timer.activate()
                    }
                } onCancel: { timer.cancel() }
                #if DEBUG
                if Task.isCancelled { CompanionDispatcherWarmupDiagnostics.record(stage: 6, flags: ["owner": self != nil, "cancelled": true], clock: clock) }
                #endif
            }
        }
        installPanIfNeeded()
        pan?.isEnabled = active && presented && canDismiss
        // Keep the currently visible graph through zoom-out; install the hidden snapshot after completion.
        if presented || (!shown && !working && warmedKey == nil) { updateHostedContent() }
        if !active {
            scheduled?.cancel(); scheduled = nil
            cancelAnimation(); lastProgress = 0
            snapToVisibility(presented)
            return
        }
        scheduleReconcile()
    }

    private func scheduleReconcile() {
        guard scheduled == nil else { return }
        scheduled = Task { @MainActor [weak self, clock] in
            await Task.yield()
            // SwiftUI can publish the first desktop before its native anchor enters the hierarchy.
            // Retain no owner across this cancellable wait; a later update is not required.
            for _ in 0..<120 {
                guard !Task.isCancelled, self?.awaitsContainer == true else { break }
                do { try await clock.sleep(.milliseconds(16)) } catch { return }
            }
            guard !Task.isCancelled, self?.disposed == false else { return }
            self?.scheduled = nil
            // A detached scene must not keep waking MainActor. A later attachment or update gets a fresh attempt.
            guard self?.awaitsContainer == false else { return }
            self?.reconcile()
        }
    }

    /// The anchor can reach a window after the bounded wait gave up, with no further SwiftUI update to retry (#1325).
    fileprivate func anchorDidAttach() {
        guard !disposed, active, presented != shown else { return }
        scheduleReconcile()
    }

    private var awaitsContainer: Bool {
        !disposed && (presented || shown) && parentController() == nil && hosting?.parent == nil
    }

    private func installPanIfNeeded() {
        guard pan == nil else { return }
        let target = CompanionDispatcherPanTarget(owner: self)
        let pan = UIPanGestureRecognizer(target: target, action: #selector(CompanionDispatcherPanTarget.panned(_:)))
        pan.maximumNumberOfTouches = 1; pan.delegate = target
        anchor.addGestureRecognizer(pan)
        self.pan = pan; gestureTarget = target
    }

    func setDismissalProgress(_ progress: CGFloat) {
        guard !disposed else { return }
        dismissalProgress = min(0.95, max(0, progress)); reconcile()
    }
    fileprivate func shouldBegin(_ pan: UIPanGestureRecognizer) -> Bool {
        guard presented, shown, canDismiss, !disposed, !suspendingGesture else { return false }
        let location = pan.location(in: anchor), delta = pan.translation(in: anchor), velocity = pan.velocity(in: anchor)
        return CompanionDispatcherDismissal.drag(start: CGPoint(x: location.x - delta.x, y: location.y - delta.y),
            translation: CGSize(width: velocity.x, height: velocity.y), predicted: .zero, size: anchor.bounds.size) != nil
    }
    fileprivate func panned(_ pan: UIPanGestureRecognizer) {
        guard !disposed, !suspendingGesture else { return }
        let delta = pan.translation(in: anchor), location = pan.location(in: anchor), velocity = pan.velocity(in: anchor)
        let drag = CompanionDispatcherDismissal.drag(start: CGPoint(x: location.x - delta.x, y: location.y - delta.y),
            translation: CGSize(width: delta.x, height: delta.y),
            predicted: CGSize(width: delta.x + velocity.x * 0.2, height: delta.y + velocity.y * 0.2), size: anchor.bounds.size)
        switch pan.state {
        case .began, .changed: setDismissalProgress(drag?.progress ?? 0)
        case .ended:
            dismissalProgress = 0
            if drag?.shouldClose == true && closeRequested() { presented = false }
            reconcile()
        case .cancelled, .failed: setDismissalProgress(0)
        default: break
        }
    }

    func reconcile() {
        guard !disposed else { return }
        guard let parent = parentController() ?? hosting?.parent else { return }
        if !presented && !shown {
            updateHostedContent()
            cacheSource(in: anchor)
            return
        }
        if presented && dismissalProgress > 0 {
            cancelAnimation()
            applyProgress(dismissalProgress, in: anchor)
            lastProgress = dismissalProgress
            return
        }
        if !presented, shown, let controller = hosting, controller.presentedViewController != nil {
            guard scheduled == nil else { return }
            scheduled = Task { @MainActor [weak self, controller] in
                await CompanionDispatcherPresentationOwner.dismissSheet(from: controller)
                guard !Task.isCancelled, self?.disposed == false, self?.hosting === controller else { return }
                self?.scheduled = nil
                self?.reconcile()
            }
            return
        }
        guard !working else { return }
        if presented == shown && lastProgress == 0 {
            if shown, let view = hosting?.view { anchor.bringSubviewToFront(view) }
            return
        }
        CompanionDispatcherMotionTrace.begin(self, appearing: presented)
        if hosting == nil {
            commitContent?()
            let initial = makeContent?() ?? content
            content = initial
            hosting = UIHostingController(rootView: initial)
            hostedContentKey = contentKey
        }
        guard let hosting else { return }
        let appearing = presented
        var firstLayoutSeconds: CFTimeInterval = 0
        if appearing && !shown {
            cacheSource(in: anchor)
            let attaching = hosting.parent == nil
            if attaching { parent.addChild(hosting) }
            hosting.view.transform = .identity
            hosting.view.frame = anchor.bounds
            hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hosting.view.backgroundColor = .clear
            if hosting.view.superview !== anchor { anchor.addSubview(hosting.view) }
            else { anchor.bringSubviewToFront(hosting.view) }
            if attaching { hosting.didMove(toParent: parent) }
            hosting.view.isHidden = false
            anchor.window?.endEditing(true)
            anchor.isUserInteractionEnabled = true; anchor.accessibilityElementsHidden = false
            hosting.beginAppearanceTransition(true, animated: true)
            appearanceInFlight = true
            if !hasOpened && warmedKey == nil {
                // Prepare the real full-size graph before the native transform starts. Otherwise
                // SwiftUI's first layout is deferred into the first animated display transaction.
                firstLayoutSeconds = CompanionDispatcherMotionTrace.prepareLayout(self, view: hosting.view)
            }
            hasOpened = true
            // The warm graph is protected only until it is consumed. Ordinary close must
            // install the hidden snapshot so conversation tasks and its performance lease stop.
            warmedKey = nil
            applyProgress(1, in: anchor)
        } else if !appearing {
            cacheSource(in: anchor) // Rotation/sidebar adaptation may have moved the return slot.
            hosting.view.endEditing(true)
            hosting.beginAppearanceTransition(false, animated: true)
            appearanceInFlight = true
        }
        anchor.accessibilityViewIsModal = appearing
        hosting.view.isUserInteractionEnabled = false // The anchor shields the source until the native transition completes.
        hosting.view.accessibilityViewIsModal = appearing
        hosting.view.accessibilityElementsHidden = !appearing
        transitionKind = reduceMotion ? "crossFade" : "zoom"
        shown = appearing; working = true; lastProgress = 0
        let animation = UIViewPropertyAnimator(duration: reduceMotion ? 0.2 : 0.36, curve: .easeInOut)
        animator = animation
        animationGeneration &+= 1
        let generation = animationGeneration
        animation.addAnimations { [weak self] in
            guard let self else { return }
            self.applyProgress(appearing ? 0 : 1, in: self.anchor)
        }
        animation.addCompletion { [weak self, weak parent] _ in
            guard let self, !self.disposed, self.animationGeneration == generation else { return }
            CompanionDispatcherMotionTrace.end(self, appearing: appearing)
            self.animator = nil; self.working = false
            self.finishAppearance()
            self.hosting?.view.isUserInteractionEnabled = self.shown
            if !self.shown {
                self.hosting?.view.isHidden = true
                self.hosting?.view.transform = .identity; self.hosting?.view.alpha = 1
                if self.warmedKey == nil { self.hosting?.view.removeFromSuperview() }
                self.anchor.isUserInteractionEnabled = false; self.anchor.accessibilityElementsHidden = true
            }
            parent?.setNeedsStatusBarAppearanceUpdate()
            UIAccessibility.post(notification: .screenChanged, argument: self.shown ? self.hosting?.view : self.sourceView())
            self.reconcile()
        }
        #if DEBUG
        CompanionDispatcherMotionTrace.startFrames(self, appearing: appearing, preparationSeconds: firstLayoutSeconds)
        #else
        _ = firstLayoutSeconds
        #endif
        animation.startAnimation()
    }

    private var isQuietForWarmup: Bool {
        guard !disposed, !presented, !shown, !working, !hasOpened,
              warmupContent != nil, let parent = parentController(),
              parent.presentedViewController == nil, anchor.window?.isKeyWindow == true,
              anchor.bounds.width > 0 else { return false }
        func interacting(_ view: UIView) -> Bool {
            guard !view.isHidden, view.alpha > 0, let window = view.window,
                  view.convert(view.bounds, to: window).intersects(window.bounds) else { return false }
            if view.isFirstResponder || (view as? UIControl)?.isTracking == true { return true }
            if let scroll = view as? UIScrollView,
               scroll.isTracking || scroll.isDragging || scroll.isDecelerating { return true }
            return view.subviews.contains(where: interacting)
        }
        return !interacting(parent.view)
    }

    #if DEBUG
    /// Which quiet condition held, for the readiness diagnostics when an attempt aborts.
    private var quietDiagnostics: [String: Bool] {
        let parent = parentController()
        func interacting(_ view: UIView) -> Bool {
            guard !view.isHidden, view.alpha > 0, let window = view.window,
                  view.convert(view.bounds, to: window).intersects(window.bounds) else { return false }
            if view.isFirstResponder || (view as? UIControl)?.isTracking == true { return true }
            if let scroll = view as? UIScrollView,
               scroll.isTracking || scroll.isDragging || scroll.isDecelerating { return true }
            return view.subviews.contains(where: interacting)
        }
        return ["disposed": disposed, "presented": presented, "shown": shown, "working": working, "opened": hasOpened,
                "content": warmupContent != nil, "parent": parent != nil, "presentedChild": parent?.presentedViewController != nil,
                "keyWindow": anchor.window?.isKeyWindow == true, "hasSize": anchor.bounds.width > 0,
                "interacting": parent.map { interacting($0.view) } ?? false]
    }
    #endif

    private func prepareCachedContent() {
        #if DEBUG
        CompanionDispatcherWarmupDiagnostics.record(stage: 2, flags: ["disposed": disposed, "presented": presented, "shown": shown, "working": working, "opened": hasOpened,
            "content": warmupContent != nil, "key": warmupKey != nil, "parent": parentController() != nil, "keyWindow": anchor.window?.isKeyWindow == true, "hasSize": anchor.bounds.width > 0])
        #endif
        guard !disposed, !presented, !shown, !working, !hasOpened,
              let warmupContent, let key = warmupKey,
              let parent = parentController(), parent.presentedViewController == nil,
              anchor.window?.isKeyWindow == true, anchor.bounds.width > 0 else { return }
        guard isQuietForWarmup else { return }
        let started = CACurrentMediaTime()
        let id = OSSignpostID(log: CompanionDispatcherMotionTrace.log, object: self)
        os_signpost(.begin, log: CompanionDispatcherMotionTrace.log, name: "DispatcherIdleWarmup", signpostID: id)
        if hosting == nil { hosting = UIHostingController(rootView: warmupContent) }
        guard let hosting else { return }
        hosting.view.alpha = 0
        hosting.view.isUserInteractionEnabled = false
        hosting.view.accessibilityElementsHidden = true
        hosting.rootView = warmupContent
        hostedContentKey = nil
        if hosting.parent == nil {
            parent.addChild(hosting)
            hosting.view.frame = anchor.bounds
            hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hosting.view.backgroundColor = .clear
            hosting.view.alpha = 0
            hosting.view.isUserInteractionEnabled = false
            hosting.view.accessibilityElementsHidden = true
            anchor.addSubview(hosting.view)
            hosting.didMove(toParent: parent)
        }
        hosting.view.isHidden = false
        UIView.performWithoutAnimation { hosting.view.layoutIfNeeded() }
        hosting.view.isHidden = true; hosting.view.alpha = 1
        warmedKey = key
        self.warmupContent = nil
        os_signpost(.end, log: CompanionDispatcherMotionTrace.log, name: "DispatcherIdleWarmup", signpostID: id)
        #if DEBUG
        CompanionDispatcherMotionTrace.recordWarmup(seconds: CACurrentMediaTime() - started)
        CompanionDispatcherWarmupDiagnostics.record(stage: 3, flags: ["prepared": true])
        #endif
    }

    private func applyProgress(_ progress: CGFloat, in container: UIView) {
        guard let view = hosting?.view else { return }
        let bounds = container.bounds
        let source = sourceRect.isEmpty ? CGRect(x: bounds.maxX - 66, y: bounds.maxY - 88, width: 44, height: 44) : sourceRect
        if reduceMotion {
            view.transform = .identity
        } else {
            let x = source.midX - bounds.midX, y = source.midY - bounds.midY
            let sx = source.width / max(1, bounds.width), sy = source.height / max(1, bounds.height)
            view.transform = CGAffineTransform(translationX: x * progress, y: y * progress)
                .scaledBy(x: 1 + (sx - 1) * progress, y: 1 + (sy - 1) * progress)
        }
        view.alpha = 1 - progress
    }
    private func cancelAnimation() {
        if working { CompanionDispatcherMotionTrace.end(self, appearing: shown) }
        animationGeneration &+= 1
        if let animator, animator.state == .active { animator.stopAnimation(true) }
        animator = nil; working = false
        hosting?.view.isUserInteractionEnabled = shown
        finishAppearance()
    }
    private func snapToVisibility(_ visible: Bool) {
        guard let hosting, hosting.parent != nil else { return }
        if visible && hosting.view.superview !== anchor {
            hosting.view.transform = .identity
            hosting.view.frame = anchor.bounds
            hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            anchor.addSubview(hosting.view)
        }
        if shown != visible {
            hosting.beginAppearanceTransition(visible, animated: false)
            hosting.endAppearanceTransition()
        }
        shown = visible
        applyProgress(visible ? 0 : 1, in: anchor)
        hosting.view.isHidden = !visible; hosting.view.isUserInteractionEnabled = visible
        anchor.isUserInteractionEnabled = visible; anchor.accessibilityElementsHidden = !visible
        anchor.accessibilityViewIsModal = visible; hosting.view.accessibilityViewIsModal = visible
        hosting.view.accessibilityElementsHidden = !visible
        if !visible {
            hosting.view.transform = .identity; hosting.view.alpha = 1
            if warmedKey == nil { hosting.view.removeFromSuperview() }
            updateHostedContent()
        }
        hosting.parent?.setNeedsStatusBarAppearanceUpdate()
    }
    private func updateHostedContent() {
        // Keep the prepared graph mounted until the first open; unrelated root reports must not unmount it.
        guard presented || shown || working || warmedKey == nil, let hosting else { return }
        commitContent?()
        if let contentKey, hostedContentKey == contentKey { return }
        let next = makeContent?() ?? content
        content = next
        CompanionDispatcherMotionTrace.updateContent(self) {
            hosting.rootView = next
            hostedContentKey = contentKey
        }
    }

    private func finishAppearance() {
        guard appearanceInFlight else { return }
        hosting?.endAppearanceTransition(); appearanceInFlight = false
    }
    private func parentController() -> UIViewController? {
        var responder: UIResponder? = anchor
        while let current = responder {
            if var controller = current as? UIViewController {
                // Reach the containment root (including iPad's sidebar), but stay inside a presented demo scene.
                while let parent = controller.parent { controller = parent }
                return controller
            }
            responder = current.next
        }
        return nil
    }
    private func cacheSource(in container: UIView) {
        guard let source = sourceView(), source.bounds.width > 0, source.bounds.height > 0 else { return }
        transitionSource = source
        sourceRect = source.convert(source.bounds, to: container)
    }
    func sourceView() -> UIView? {
        func descendants(_ view: UIView) -> [UIView] {
            guard view !== anchor else { return [] } // A pushed helper's own header is never the return source.
            return [view] + view.subviews.flatMap(descendants)
        }
        if let root = parentController()?.viewIfLoaded ?? anchor.window?.rootViewController?.viewIfLoaded {
            let views = descendants(root)
            for identifier in ["companion-dispatcher-launch"] {
                if let source = views.first(where: { $0.accessibilityIdentifier == identifier && !$0.isHidden && $0.alpha > 0 }) { return source }
            }
            if let bar = views.compactMap({ $0 as? UITabBar }).first {
                return descendants(bar).compactMap { $0 as? UIControl }
                    .filter { !$0.isHidden && $0.alpha > 0 && $0.bounds.width >= 44 }
                    .max { $0.convert($0.bounds, to: bar).midX < $1.convert($1.bounds, to: bar).midX } ?? transitionSource
            }
        }
        return transitionSource
    }

    @discardableResult func stop() -> Task<Void, Never> {
        #if DEBUG
        CompanionDispatcherWarmupDiagnostics.record(stage: 7, flags: ["opened": hasOpened, "hasTask": warmup != nil])
        #endif
        if working { CompanionDispatcherMotionTrace.end(self, appearing: shown) }
        disposed = true; animationGeneration &+= 1
        let retiredAdmission = scheduled, retiredWarmup = warmup, retainedWarmupContent = warmupContent
        scheduled = nil; warmup = nil; warmupContent = nil
        let retired = hosting, retiredAnimator = animator, retainedContent = content
        let retiredMakeContent = makeContent, retiredCommitContent = commitContent, retiredOnStop = onStop
        let retiredPan = pan, retiredTarget = gestureTarget, retainedClose = closeRequested, retainedAnchor = anchor
        pan = nil; gestureTarget = nil; closeRequested = { false }
        let retiringAppearance = appearanceInFlight
        appearanceInFlight = false
        anchor.isUserInteractionEnabled = false; anchor.accessibilityElementsHidden = true; anchor.accessibilityViewIsModal = false
        hosting = nil; animator = nil; content = AnyView(EmptyView()); makeContent = nil; commitContent = nil; onStop = nil
        contentKey = nil; hostedContentKey = nil; transitionSource = nil
        retiredOnStop?()
        return Task { @MainActor in
            retiredAdmission?.cancel(); retiredWarmup?.cancel()
            await CompanionDispatcherPresentationOwner.retire(retired, animator: retiredAnimator, finishAppearance: retiringAppearance, anchor: retainedAnchor, pan: retiredPan, target: retiredTarget)
            withExtendedLifetime((retainedAnchor, retired, retiredAnimator, retainedContent, retiredMakeContent, retiredCommitContent, retiredOnStop, retiredPan, retiredTarget, retainedClose, retiredAdmission, retiredWarmup, retainedWarmupContent)) {}
        }
    }
    private static func retire(_ controller: UIHostingController<AnyView>?, animator: UIViewPropertyAnimator?, finishAppearance: Bool, anchor: UIView, pan: UIPanGestureRecognizer?, target: CompanionDispatcherPanTarget?) async {
        if let pan {
            pan.isEnabled = false; pan.delegate = nil
            pan.removeTarget(target, action: nil); anchor.removeGestureRecognizer(pan)
        }
        if let animator, animator.state == .active { animator.stopAnimation(true) }
        guard let controller else { return }
        if finishAppearance { controller.endAppearanceTransition() }
        await dismissSheet(from: controller)
        controller.viewIfLoaded?.endEditing(true)
        controller.willMove(toParent: nil)
        controller.viewIfLoaded?.removeFromSuperview()
        let parent = controller.parent
        controller.removeFromParent()
        controller.rootView = AnyView(EmptyView())
        parent?.setNeedsStatusBarAppearanceUpdate()
    }
    private static func dismissSheet(from controller: UIHostingController<AnyView>) async {
        // Await the actual sheet transition before dismissing it; removal cannot strand a child-owned presenter.
        if let sheet = controller.presentedViewController {
            if (sheet.isBeingPresented || sheet.isBeingDismissed), let transition = sheet.transitionCoordinator {
                await withCheckedContinuation { continuation in
                    _ = transition.animate(alongsideTransition: nil) { _ in continuation.resume() }
                }
            }
            if controller.presentedViewController != nil {
                await withCheckedContinuation { continuation in controller.dismiss(animated: false) { continuation.resume() } }
            }
        }
    }

}

/// Reports window attachment to its owner. Its only pointer is weak.
private final class CompanionDispatcherAnchorView: UIView {
    weak var owner: CompanionDispatcherPresentationOwner?
    nonisolated deinit {}
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { owner?.anchorDidAttach() }
    }
}

/// The native recognizer's target/delegate owns no UIKit resource or closure; its only pointer is weak.
private nonisolated final class CompanionDispatcherPanTarget: NSObject, UIGestureRecognizerDelegate, @unchecked Sendable {
    private weak var owner: CompanionDispatcherPresentationOwner?
    @MainActor init(owner: CompanionDispatcherPresentationOwner) { self.owner = owner; super.init() }
    nonisolated deinit {}
    @MainActor @objc func panned(_ pan: UIPanGestureRecognizer) { owner?.panned(pan) }
    @MainActor func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        return owner?.shouldBegin(pan) ?? false
    }
    @MainActor func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}

/// Status-only native intervals: no content, host identity or retained presentation owner.
@MainActor private enum CompanionDispatcherMotionTrace {
    static let log = OSLog(subsystem: "com.Agent-Clubhouse.Go", category: "DispatcherMotion")
    static func begin(_ owner: AnyObject, appearing: Bool) {
        let id = OSSignpostID(log: log, object: owner)
        if appearing { os_signpost(.animationBegin, log: log, name: "DispatcherOpen", signpostID: id) }
        else { os_signpost(.animationBegin, log: log, name: "DispatcherClose", signpostID: id) }
    }
    static func end(_ owner: AnyObject, appearing: Bool) {
        let id = OSSignpostID(log: log, object: owner)
        if appearing { os_signpost(.end, log: log, name: "DispatcherOpen", signpostID: id) }
        else { os_signpost(.end, log: log, name: "DispatcherClose", signpostID: id) }
        #if DEBUG
        probes.removeValue(forKey: ObjectIdentifier(owner))?.finish()
        #endif
    }
    static func updateContent(_ owner: AnyObject, _ update: () -> Void) {
        #if DEBUG
        CompanionDispatcherPresentationProbe.onContentUpdate?()
        #endif
        let id = OSSignpostID(log: log, object: owner)
        os_signpost(.begin, log: log, name: "DispatcherContentUpdate", signpostID: id)
        update()
        os_signpost(.end, log: log, name: "DispatcherContentUpdate", signpostID: id)
    }
    static func prepareLayout(_ owner: AnyObject, view: UIView) -> CFTimeInterval {
        let id = OSSignpostID(log: log, object: owner)
        os_signpost(.begin, log: log, name: "DispatcherPrepareLayout", signpostID: id)
        let started = CACurrentMediaTime()
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
        let elapsed = CACurrentMediaTime() - started
        os_signpost(.end, log: log, name: "DispatcherPrepareLayout", signpostID: id)
        return elapsed
    }
    #if DEBUG
    static func recordWarmup(seconds: CFTimeInterval) {
        guard ProcessInfo.processInfo.arguments.contains("--dispatcher-motion-probe") else { return }
        let row: [String: Any] = ["mainThreadWallMS": seconds * 1_000, "finishedEpochMS": Date().timeIntervalSince1970 * 1_000]
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("DispatcherWarmupMetrics.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            do { try handle.seekToEnd(); try handle.write(contentsOf: data + Data([10])) } catch { }
        }
    }
    private static var probes: [ObjectIdentifier: CompanionDispatcherFrameProbe] = [:]
    static func startFrames(_ owner: AnyObject, appearing: Bool, preparationSeconds: CFTimeInterval = 0) {
        guard ProcessInfo.processInfo.arguments.contains("--dispatcher-motion-probe") else { return }
        let key = ObjectIdentifier(owner)
        probes.removeValue(forKey: key)?.finish(expired: true)
        probes[key] = CompanionDispatcherFrameProbe(dispatcherMotionKind: appearing ? "open" : "close", ownerID: key, preparationSeconds: preparationSeconds, movingView: (owner as? CompanionDispatcherPresentationOwner)?.hosting?.view)
    }
    static func expire(_ probe: CompanionDispatcherFrameProbe, key: ObjectIdentifier) {
        guard probes[key] === probe else { return }
        probes.removeValue(forKey: key)?.finish(expired: true)
    }
    #endif
}

#if DEBUG
/// Opt-in simulator fallback when XCTest exports no animation hitch metrics. Samples main-run-loop
/// display callbacks, not render-server/GPU presentation. Never enabled in production Release builds.
@MainActor private final class CompanionDispatcherFrameProbe: NSObject {
    private let kind: String
    private let ownerID: ObjectIdentifier
    private let preparationSeconds: CFTimeInterval
    private var started: CFTimeInterval = 0
    private var startedEpoch: TimeInterval = 0
    private var firstMovedEpoch: TimeInterval?
    private var firstMovementSource: String?
    private var probeSetupMS: Double = 0
    private let initialTransform: CGAffineTransform
    private let initialOpacity: Float
    private weak var movingView: UIView?
    private var previous: CFTimeInterval
    private var frames = 0
    private var dropped = 0
    private var maximumGap: CFTimeInterval = 0
    // The run loop retains the link, whose target retains this probe. The probe has only a WEAK
    // return edge. finish invalidates that link before releasing the trace registry's ownership.
    private weak var link: CADisplayLink?

    init(dispatcherMotionKind: String, ownerID: ObjectIdentifier, preparationSeconds: CFTimeInterval, movingView: UIView?) {
        let setupStarted = CACurrentMediaTime()
        kind = dispatcherMotionKind
        self.movingView = movingView
        initialTransform = movingView?.transform ?? .identity
        initialOpacity = movingView?.layer.opacity ?? 0
        self.ownerID = ownerID
        self.preparationSeconds = preparationSeconds
        previous = CACurrentMediaTime()
        super.init()
        let displayLink = CADisplayLink(target: self, selector: #selector(tick(_:)))
        displayLink.preferredFramesPerSecond = 60
        link = displayLink
        displayLink.add(to: .main, forMode: .common)
        // Link registration is instrumentation, not an animation frame. Start after it completes.
        started = CACurrentMediaTime(); previous = started
        startedEpoch = Date().timeIntervalSince1970
        probeSetupMS = (started - setupStarted) * 1_000
    }
    // Only scalars, a String and a weak reference are released here; all invalidation is explicit.
    nonisolated deinit {}

    @objc private func tick(_ displayLink: CADisplayLink) {
        sample(at: displayLink.timestamp)
        observeMovement(source: "displayLink")
        frames += 1
        // Even owner release without a completion cannot leave this opt-in diagnostic ticking.
        // An expired row is rejected by the measurement audit rather than called a complete sample.
        if displayLink.timestamp - started >= 3 { CompanionDispatcherMotionTrace.expire(self, key: ownerID) }
    }
    private func sample(at timestamp: CFTimeInterval) {
        guard timestamp > previous else { return }
        let gap = timestamp - previous
        maximumGap = max(maximumGap, gap)
        // Requested 60 Hz. Round to the nearest nominal slot to tolerate callback timestamp noise.
        dropped += max(0, Int((gap * 60).rounded()) - 1)
        previous = timestamp
    }
    private func observeMovement(source: String) {
        guard firstMovedEpoch == nil, let layer = movingView?.layer.presentation(),
              layer.affineTransform() != initialTransform || layer.opacity != initialOpacity else { return }
        firstMovedEpoch = Date().timeIntervalSince1970
        firstMovementSource = source
    }
    func finish(expired: Bool = false) {
        observeMovement(source: "completionUpperBound")
        let ended = CACurrentMediaTime()
        // Include a final main-thread stall even if completion runs before another display callback.
        sample(at: ended)
        link?.invalidate(); link = nil
        var row: [String: Any] = [
            "case": ProcessInfo.processInfo.environment["GO_DISPATCHER_MOTION_CASE"] ?? "unknown",
            "kind": kind, "seconds": ended - started, "callbacks": frames,
            "estimatedDroppedFrames": dropped, "maximumGapMS": maximumGap * 1_000,
            "requestedFPS": 60, "expired": expired, "prepareLayoutMS": preparationSeconds * 1_000,
            "startedEpochMS": startedEpoch * 1_000, "endedEpochMS": Date().timeIntervalSince1970 * 1_000,
            "probeSetupMS": probeSetupMS
        ]
        if let firstMovedEpoch {
            row["firstMovedEpochMS"] = firstMovedEpoch * 1_000
            row["firstMovementSource"] = firstMovementSource
        }
        // Numeric-only synthetic measurements, written after sampling has stopped, outside motion.
        // No host, transcript, draft, identity or other app data enters the file.
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            data.append(0x0a)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("DispatcherMotionFrames.jsonl")
            if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
        } catch {
            // The benchmark validates the exact sample count; missing diagnostics cannot pass it.
            os_log(.error, log: CompanionDispatcherMotionTrace.log, "Dispatcher frame probe write failed")
        }
    }
}
#endif

#if DEBUG
/// Opt-in, content-free hosted counter for Dispatcher presentation root updates.
@MainActor enum CompanionDispatcherPresentationProbe {
    static var onContentUpdate: (() -> Void)?
}

/// Opt-in readiness diagnostics only: booleans and fixed stage numbers, no identity or content.
@MainActor enum CompanionDispatcherWarmupDiagnostics {
    /// Test observation of each stage, independent of the opt-in launch-argument log.
    static var observe: ((Int, [String: Bool]) -> Void)?
    static func record(stage: Int, flags: [String: Bool], clock: AnnexClock? = nil) {
        observe?(stage, flags)
        guard ProcessInfo.processInfo.arguments.contains("--dispatcher-warmup-readiness") else { return }
        var row: [String: Any] = flags
        row["stage"] = stage
        row["uptimeMS"] = CACurrentMediaTime() * 1_000
        if let clock {
            row["clockEpochMS"] = clock.now().timeIntervalSince1970 * 1_000
            row["wallEpochMS"] = Date().timeIntervalSince1970 * 1_000
            row["clockMonotonicMS"] = clock.monotonicNow() * 1_000
            row["systemUptimeMS"] = ProcessInfo.processInfo.systemUptime * 1_000
        }
        guard var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        data.append(10)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DispatcherWarmupReadiness.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { try? Data().write(to: url) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd(); try? handle.write(contentsOf: data)
    }
}
#endif
