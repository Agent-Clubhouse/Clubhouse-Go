import UIKit
import XCTest

/// Shared by the lag tests: the window is laid out on every frame while a condition or a body counter settles.
extension UIWindow {
    func wait(timeout: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
              _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Condition not met within \(timeout)", file: file, line: line)
                return
            }
            layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Returns after eight frames in a row without a change in `counter`.
    func settle(frames: Int = 120, file: StaticString = #filePath, line: UInt = #line, counter: () -> Int) async throws {
        var last = counter(), quiet = 0
        for _ in 0..<frames {
            layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            let current = counter()
            if current == last { quiet += 1 } else { quiet = 0; last = current }
            if quiet >= 8 { return }
        }
        XCTFail("The mounted fixture never reached a quiet rendering boundary", file: file, line: line)
    }
}

/// Main-thread hitches as gaps between display-link callbacks.
@MainActor final class MainThreadHitchSampler: NSObject {
    struct Summary {
        let hitchMS: Double
        let maxGapMS: Double
        let p95GapMS: Double
        let droppedFrames: Int
    }

    private var link: CADisplayLink?
    private var previous: CFTimeInterval = 0
    private var gapsMS: [Double] = []
    private var hitchMS: Double = 0
    private var droppedFrames = 0

    nonisolated deinit {}

    func start() {
        gapsMS.removeAll()
        hitchMS = 0
        droppedFrames = 0
        let displayLink = CADisplayLink(target: self, selector: #selector(tick(_:)))
        displayLink.preferredFramesPerSecond = 60
        link = displayLink
        previous = CACurrentMediaTime()
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ displayLink: CADisplayLink) {
        let now = CACurrentMediaTime()
        let gapMS = max(0, (now - previous) * 1_000)
        previous = now
        gapsMS.append(gapMS)
        let nominalMS = 1_000.0 / 60.0
        if gapMS > nominalMS + 5.0 {
            hitchMS += (gapMS - nominalMS)
        }
        droppedFrames += max(0, Int((gapMS / nominalMS).rounded()) - 1)
    }

    func stop() -> Summary {
        let now = CACurrentMediaTime()
        let tailGapMS = max(0, (now - previous) * 1_000)
        gapsMS.append(tailGapMS)
        let nominalMS = 1_000.0 / 60.0
        if tailGapMS > nominalMS + 5.0 {
            hitchMS += (tailGapMS - nominalMS)
        }
        droppedFrames += max(0, Int((tailGapMS / nominalMS).rounded()) - 1)
        link?.invalidate()
        link = nil
        let sorted = gapsMS.sorted()
        let p95Index = sorted.isEmpty ? 0 : min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
        return Summary(hitchMS: hitchMS, maxGapMS: sorted.last ?? 0,
                       p95GapMS: sorted.isEmpty ? 0 : sorted[p95Index], droppedFrames: droppedFrames)
    }
}
