#if DEBUG
import SwiftUI
import UIKit

/// Only installed by the explicit header-reflow fixture flag. Samples rendered UIKit geometry on the main run
/// loop, without serializing the transcript or waiting for an accessibility round trip on every observation.
@MainActor @Observable final class CompanionHeaderReflowRecorder {
    enum Part: String { case identity, actions, leading }

    struct Range: Codable {
        var minX: CGFloat
        var maxX: CGFloat
        var minWidth: CGFloat
        var maxWidth: CGFloat
        private enum CodingKeys: String, CodingKey { case minX = "x", maxX = "X", minWidth = "w", maxWidth = "W" }

        init(_ frame: CGRect) {
            minX = Self.round(frame.minX); maxX = minX
            minWidth = Self.round(frame.width); maxWidth = minWidth
        }

        mutating func include(_ frame: CGRect) {
            minX = min(minX, Self.round(frame.minX)); maxX = max(maxX, Self.round(frame.minX))
            minWidth = min(minWidth, Self.round(frame.width)); maxWidth = max(maxWidth, Self.round(frame.width))
        }
        private static func round(_ value: CGFloat) -> CGFloat { (value * 1_000).rounded() / 1_000 }
    }

    struct Phase: Codable {
        var samples = 0
        var missing = 0
        var violations = 0
        var firstViolations: [String] = []
        var ranges: [String: Range] = [:]
        var streamedChunks = 0
        // Keep diagnostics in memory for hosted negative proof; the bounded AX report carries counts/ranges.
        private enum CodingKeys: String, CodingKey {
            case samples = "s", missing = "m", violations = "v", streamedChunks = "t"
        }
    }

    struct Report: Codable {
        let finished: Bool
        let disturbances: Int
        let phases: [Phase]
        let ranges: [String: Range]
        private enum CodingKeys: String, CodingKey { case finished = "f", disturbances = "d", phases = "p", ranges = "r" }
    }

    private final class WeakView {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
        // Only weak storage; releasing the wrapper cannot destroy a UIView. Reviewed in isolated-deinit.md.
        nonisolated deinit {}
    }

    private final class DisplayTarget: NSObject {
        weak var recorder: CompanionHeaderReflowRecorder?
        init(_ recorder: CompanionHeaderReflowRecorder) { self.recorder = recorder }
        // NSObject base plus weak storage only; the recorder owns/invalidates the link on MainActor.
        nonisolated deinit {}
        @objc func tick(_ link: CADisplayLink) { recorder?.sample(at: CACurrentMediaTime()) }
    }

    // Observed only at phase boundaries, never once per display frame.
    private(set) var completedPhases = 0
    private(set) var isRecording = false
    var finished: Bool { completedPhases == 3 }
    @ObservationIgnored var streamedChunk = 0
    @ObservationIgnored private var views: [Part: WeakView] = [:]
    @ObservationIgnored private var phases: [Phase] = [Phase](repeating: Phase(), count: 3)
    @ObservationIgnored private var chunks: [Set<Int>] = [Set<Int>](repeating: [], count: 3)
    @ObservationIgnored private(set) var displayLink: CADisplayLink?
    @ObservationIgnored private var beganAt: CFTimeInterval = 0
    @ObservationIgnored private var seenFull = false

    // Never isolated deinit: iOS 26.0 aborts releasing one inside a task-local scope (#1144).
    nonisolated deinit {
        Task { @MainActor [displayLink] in
            displayLink?.invalidate()
        }
    }

    func register(_ view: UIView, part: Part) { views[part] = WeakView(view) }

    func unregister(_ view: UIView, part: Part) {
        if views[part]?.view === view { views[part] = nil }
    }

    /// The test calls this after each disturbance returns. AX delays between phases cannot consume observation
    /// time. The phases total 14 seconds; post-disturbance phases retain the existing 1-second missing grace.
    func beginPhase() {
        guard !isRecording, !finished else { return }
        beganAt = CACurrentMediaTime()
        isRecording = true
        let link = CADisplayLink(target: DisplayTarget(self), selector: #selector(DisplayTarget.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    func stop() { displayLink?.invalidate(); displayLink = nil }

    var report: Report {
        var ranges: [String: Range] = [:]
        for phase in phases {
            for (part, range) in phase.ranges {
                if var prior = ranges[part] {
                    prior.minX = min(prior.minX, range.minX); prior.maxX = max(prior.maxX, range.maxX)
                    prior.minWidth = min(prior.minWidth, range.minWidth); prior.maxWidth = max(prior.maxWidth, range.maxWidth)
                    ranges[part] = prior
                } else { ranges[part] = range }
            }
        }
        return Report(finished: finished, disturbances: max(0, completedPhases - 1), phases: phases, ranges: ranges)
    }

    var summary: String {
        guard let data = try? JSONEncoder().encode(report) else { return "encoding failed" }
        return String(decoding: data, as: UTF8.self)
    }

    private func visible(_ view: UIView) -> Bool {
        guard view.window != nil, !view.bounds.isEmpty else { return false }
        var ancestor: UIView? = view
        while let current = ancestor {
            if current.isHidden || current.alpha < 0.01 { return false }
            ancestor = current.superview
        }
        return true
    }

    private func frame(_ part: Part, in window: UIWindow) -> CGRect? {
        guard let view = views[part]?.view, view.window === window, visible(view) else { return nil }
        return renderedFrame(view, in: window)
    }

    private func renderedFrame(_ view: UIView, in window: UIWindow) -> CGRect {
        // Sample an animation's visible position as well as settled layout, rather than only its model target.
        if let layer = view.layer.presentation() {
            return layer.convert(layer.bounds, to: window.layer.presentation() ?? window.layer)
        }
        return view.convert(view.bounds, to: window)
    }

    /// UIKit owns Back and the fixture's native leading Menu. Use the visible control's actual bounds rather
    /// than the hidden SwiftUI alignment reservation; a Menu's native toolbar host discards SwiftUI backgrounds.
    private func leadingFrame(in window: UIWindow) -> CGRect? {
        if let leading = frame(.leading, in: window) { return leading }
        var ancestor = views[.identity]?.view?.superview
        while let view = ancestor {
            if let bar = view as? UINavigationBar {
                var candidates: [CGRect] = []
                func walk(_ child: UIView) {
                    guard visible(child) else { return }
                    if child is UIControl, child.isUserInteractionEnabled {
                        let rect = renderedFrame(child, in: window)
                        if rect.minX < window.bounds.midX { candidates.append(rect) }
                    }
                    child.subviews.forEach(walk)
                }
                bar.subviews.forEach(walk)
                return candidates.min { $0.minX < $1.minX }
            }
            ancestor = view.superview
        }
        return nil
    }

    private func sample(at now: CFTimeInterval) {
        guard isRecording else { return }
        let phase = completedPhases
        let elapsed = now - beganAt
        if elapsed >= (phase == 0 ? 2 : 6), (phase > 0 || phases[phase].samples >= 30 || elapsed >= 6) {
            stop()
            isRecording = false
            completedPhases += 1
            return
        }
        let outsideGrace = phase == 0 || elapsed > 1
        guard let window = views[.identity]?.view?.window ?? views[.actions]?.view?.window,
              let identity = frame(.identity, in: window), let actions = frame(.actions, in: window) else {
            if seenFull, outsideGrace {
                phases[phase].missing += 1
                violation("name or actions missing from the header", phase: phase)
            }
            return
        }
        seenFull = true
        if outsideGrace {
            phases[phase].samples += 1
            chunks[phase].insert(streamedChunk)
            phases[phase].streamedChunks = chunks[phase].count
        }
        let leading = leadingFrame(in: window)
        let measured: [(Part, CGRect?)] = [(.identity, identity), (.actions, actions), (.leading, leading)]
        for (part, frame) in measured.compactMap({ part, frame in
            frame.map { (part, $0) }
        }) {
            if phases[phase].ranges[part.rawValue] == nil { phases[phase].ranges[part.rawValue] = Range(frame) }
            else { phases[phase].ranges[part.rawValue]?.include(frame) }
        }
        var problems: [String] = []
        if actions.maxX > window.bounds.maxX + 0.5 { problems.append("actions past the right edge") }
        if identity.maxX + 4 > actions.minX { problems.append("identity overlaps actions") }
        if let leading {
            if identity.minX - 4 < leading.maxX { problems.append("identity overlaps the leading item") }
        } else if outsideGrace {
            problems.append("leading control could not be measured")
        }
        if abs(identity.midX - window.bounds.midX) > 1 { problems.append("identity off centre") }
        if !problems.isEmpty {
            violation("\(problems.joined(separator: ", ")) identity=\(identity) actions=\(actions) leading=\(String(describing: leading))",
                      phase: phase)
        }
    }

    private func violation(_ message: String, phase: Int) {
        phases[phase].violations += 1
        if phases[phase].firstViolations.count < 20 { phases[phase].firstViolations.append(message) }
    }
}

private struct CompanionHeaderReflowRecorderKey: EnvironmentKey {
    static let defaultValue: CompanionHeaderReflowRecorder? = nil
}

extension EnvironmentValues {
    var headerReflowRecorder: CompanionHeaderReflowRecorder? {
        get { self[CompanionHeaderReflowRecorderKey.self] }
        set { self[CompanionHeaderReflowRecorderKey.self] = newValue }
    }
}

struct CompanionHeaderReflowProbe: View {
    let part: CompanionHeaderReflowRecorder.Part
    @Environment(\.headerReflowRecorder) private var recorder

    var body: some View {
        if let recorder { Anchor(recorder: recorder, part: part).allowsHitTesting(false).accessibilityHidden(true) }
    }

    private struct Anchor: UIViewRepresentable {
        let recorder: CompanionHeaderReflowRecorder
        let part: CompanionHeaderReflowRecorder.Part

        final class View: UIView {
            weak var recorder: CompanionHeaderReflowRecorder?
            var part = CompanionHeaderReflowRecorder.Part.identity
        }

        func makeUIView(context: Context) -> View {
            let view = View()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            return view
        }

        func updateUIView(_ view: View, context: Context) {
            view.recorder = recorder; view.part = part
            recorder.register(view, part: part)
        }

        static func dismantleUIView(_ view: View, coordinator: ()) { view.recorder?.unregister(view, part: view.part) }
    }
}

struct CompanionHeaderReflowControls: View {
    let recorder: CompanionHeaderReflowRecorder

    var body: some View {
        Group {
            if recorder.finished {
                Text("Header recording complete")
                    .accessibilityIdentifier("header-reflow-result")
                    .accessibilityValue(recorder.summary)
            } else if !recorder.isRecording {
                Button("Record header phase \(recorder.completedPhases)") { recorder.beginPhase() }
                    .accessibilityIdentifier("header-reflow-record-\(recorder.completedPhases)")
            } else {
                Text("Recording header phase \(recorder.completedPhases)")
            }
        }
        .font(.caption).padding(8).background(.black).foregroundStyle(.white)
    }
}
#endif
