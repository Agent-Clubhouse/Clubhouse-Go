import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherFirstLayoutTests: XCTestCase {
    func testFirstHostedLayoutIsReadyBeforeZoomStarts() async throws {
        try await assertFirstLayout(reduceMotion: false)
    }

    func testFirstHostedLayoutIsReadyBeforeReduceMotionStarts() async throws {
        try await assertFirstLayout(reduceMotion: true)
    }

    private func assertFirstLayout(reduceMotion: Bool) async throws {
        let root = UIViewController()
        root.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let owner = CompanionDispatcherPresentationOwner()
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        let recorder = DispatcherInitialLayoutRecorder()
        // A windowless containment root cannot receive an automatic display commit. The owner
        // must prepare its real, full-size hosted graph before asking Core Animation to move it.
        owner.update(content: AnyView(DispatcherInitialLayoutMarker(recorder: recorder)
            .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()),
            presented: true, reduceMotion: reduceMotion)
        await owner.scheduled?.value
        let controller = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(controller.parent === root)
        XCTAssertTrue(recorder.sizes.contains(CGSize(width: 390, height: 844)),
                      "The first animation must start with laid-out content, without depending on its first display callback")
        XCTAssertEqual(owner.transitionKind, reduceMotion ? "crossFade" : "zoom")
        await owner.stop().value
    }
}

@MainActor private final class DispatcherInitialLayoutRecorder {
    var sizes: [CGSize] = []
    nonisolated deinit {}
}

@MainActor private struct DispatcherInitialLayoutMarker: UIViewRepresentable {
    let recorder: DispatcherInitialLayoutRecorder
    func makeUIView(context: Context) -> DispatcherInitialLayoutMarkerView {
        DispatcherInitialLayoutMarkerView(recorder: recorder)
    }
    func updateUIView(_ view: DispatcherInitialLayoutMarkerView, context: Context) {}
}

@MainActor private final class DispatcherInitialLayoutMarkerView: UIView {
    let recorder: DispatcherInitialLayoutRecorder
    init(recorder: DispatcherInitialLayoutRecorder) {
        self.recorder = recorder
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("Test marker is created programmatically") }
    override func layoutSubviews() {
        super.layoutSubviews()
        recorder.sizes.append(bounds.size)
    }
    nonisolated deinit {}
}
