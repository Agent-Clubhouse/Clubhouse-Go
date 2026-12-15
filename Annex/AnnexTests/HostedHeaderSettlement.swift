import XCTest
import UIKit
@testable import ClubhouseGo

/// An initial measurement boundary, not a filter on work during a measured phase (Refs #1299).
/// A quiet body counter alone can finish before the native header's delayed settled sample.
@MainActor enum HostedHeaderSettlement {
    private enum Failure: Error { case timedOut }

    static func wait(in window: UIWindow, target: CompanionTarget, title: String,
                     counter: () -> Int, timeout: Duration = .seconds(10),
                     file: StaticString = #filePath, line: UInt = #line) async throws {
        let samples = Samples()
        let oldWrite = CompanionConversationBuildProbe.recordHeaderSideStateWrite
        CompanionConversationBuildProbe.recordHeaderSideStateWrite = { changed in
            oldWrite?(changed)
            if changed == target { samples.writes += 1 }
        }
        defer { CompanionConversationBuildProbe.recordHeaderSideStateWrite = oldWrite }

        let deadline = ContinuousClock.now + timeout
        var last = counter(), lastWrites = samples.writes, quiet = 0
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            if let pair = selectedPair(in: window, title: title) {
                samples.reconcile(pair)
                if !samples.isReady {
                    // Observe the REAL sampler's settled flag and forward its exact values unchanged.
                    // One-shot wrappers restore the production callback before it commits State.
                    for (side, anchor) in pair.anchors.enumerated() {
                        guard let original = anchor.correct else { continue }
                        let identity = ObjectIdentifier(anchor)
                        anchor.correct = { [weak anchor, weak samples] frame, width, settled in
                            anchor?.correct = original
                            original(frame, width, settled)
                            samples?.record(side: side, identity: identity, frame: frame,
                                            width: width, settled: settled)
                        }
                        anchor.requestSample()
                    }
                }
            } else {
                samples.clear()
            }
            try await Task.sleep(for: .milliseconds(16))
            let current = counter()
            let pair = selectedPair(in: window, title: title)
            if let pair { samples.reconcile(pair) }
            if pair != nil && samples.isReady && current == last && samples.writes == lastWrites {
                quiet += 1
                if quiet >= 8 {
                    print("HOSTED_HEADER_SETTLED leading=true trailing=true drainedFrames=\(quiet)")
                    return
                }
            } else { quiet = 0 }
            last = current
            lastWrites = samples.writes
        }
        XCTFail("Selected header did not report both settled sides and drain view work", file: file, line: line)
        throw Failure.timedOut
    }

    private struct Pair {
        let bar: UINavigationBar
        let anchors: [CompanionToolbarIdentityCenter.Anchor]
    }

    private static func selectedPair(in window: UIWindow, title: String) -> Pair? {
        func all(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(all) }
        func isVisible(_ view: UIView) -> Bool {
            var ancestor: UIView? = view
            while let current = ancestor {
                if current.isHidden || current.alpha == 0 { return false }
                ancestor = current.superview
            }
            return view.convert(view.bounds, to: window).intersects(window.bounds)
        }
        // A presented Dispatcher can cover a retained Home stack. Prefer the foreground bar,
        // not an older conversation with the same title in a hidden/covered ancestor.
        for bar in all(window).compactMap({ $0 as? UINavigationBar }).reversed() {
            guard bar.window === window, isVisible(bar),
                  bar.topItem?.title == title, bar.bounds.width > 0,
                  let navigation = bar.delegate as? UINavigationController,
                  navigation.transitionCoordinator == nil else { continue }
            let anchors = all(bar).compactMap { $0 as? CompanionToolbarIdentityCenter.Anchor }
                .filter { $0.window === window && $0.bounds.width > 0 }
                .sorted { $0.convert($0.bounds, to: bar).minX < $1.convert($1.bounds, to: bar).minX }
            // Leading reservation, principal title, trailing actions. Never accept the principal as a side.
            guard anchors.count == 3 else { continue }
            return Pair(bar: bar, anchors: [anchors[0], anchors[2]])
        }
        return nil
    }

    /// Plain receipts only; does not own a window, view, callback or task.
    @MainActor private final class Samples {
        struct Receipt {
            let frame: CGRect
            let width: CGFloat
        }
        var writes = 0
        private var identities: [ObjectIdentifier] = []
        private var receipts: [Int: Receipt] = [:]
        var isReady: Bool { receipts.count == 2 }
        nonisolated deinit {}

        func clear() { identities = []; receipts = [:] }

        func reconcile(_ pair: Pair) {
            let next = pair.anchors.map(ObjectIdentifier.init)
            if next != identities { identities = next; receipts = [:] }
            for (side, anchor) in pair.anchors.enumerated() {
                guard let receipt = receipts[side] else { continue }
                let frame = anchor.convert(anchor.bounds, to: pair.bar)
                if abs(receipt.width - pair.bar.bounds.width) > 0.25
                    || abs(receipt.frame.minX - frame.minX) > 0.25
                    || abs(receipt.frame.maxX - frame.maxX) > 0.25 {
                    receipts[side] = nil
                }
            }
        }

        func record(side: Int, identity: ObjectIdentifier, frame: CGRect, width: CGFloat, settled: Bool) {
            guard identities.indices.contains(side), identities[side] == identity else { return }
            receipts[side] = settled ? Receipt(frame: frame, width: width) : nil
        }
    }
}
