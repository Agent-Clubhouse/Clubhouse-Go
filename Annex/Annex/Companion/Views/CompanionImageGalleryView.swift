import SwiftUI

/// A single sheet title and dismiss policy follow the centered page. Neighbors
/// never contribute toolbar items, accessibility elements or zoom state.
struct CompanionGalleryPage {
    let request: CompanionImageGalleryRequest
    let index: Int
    let selected: Bool
    @Binding fileprivate var info: GalleryPageInfo?
}

private struct GalleryPageInfo: Equatable {
    let index: Int
    let title: String
    let zoomed: Bool
}

struct CompanionPreviewChrome: ViewModifier {
    let page: CompanionGalleryPage?
    let title: String
    let zoomed: Bool
    let close: () -> Void

    func body(content: Content) -> some View {
        if let page {
            let info = GalleryPageInfo(index: page.index, title: title, zoomed: zoomed)
            content.onChange(of: page.selected ? info : nil, initial: true) { _, next in
                if let next { page.info = next }
            }
        } else {
            content
                .interactiveDismissDisabled(zoomed)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .companionSheetChrome(kind: .readOnly, dismissIdentifier: "companion-preview-done", onDismiss: close)
        }
    }
}

struct CompanionImageGalleryView<Page: View>: View {
    let request: CompanionImageGalleryRequest
    let close: () -> Void
    let page: (CompanionGalleryPage) -> Page
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position: Int?
    @State private var info: GalleryPageInfo?
    @State private var scrolling = false

    init(request: CompanionImageGalleryRequest, close: @escaping () -> Void,
         @ViewBuilder page: @escaping (CompanionGalleryPage) -> Page) {
        self.request = request
        self.close = close
        self.page = page
        _position = State(initialValue: request.gallery.initialIndex)
    }

    private var count: Int { request.gallery.references.count }
    private var activeInfo: GalleryPageInfo? { info?.index == index ? info : nil }
    private var zoomed: Bool { activeInfo?.zoomed == true }
    private var index: Int { position ?? request.gallery.initialIndex }
    private var initialAnchor: UnitPoint {
        UnitPoint(x: CGFloat(request.gallery.initialIndex) / CGFloat(count - 1), y: 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                step(-1)
                Text("\(index + 1) / \(count)")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Image \(index + 1) of \(count)")
                    .accessibilityIdentifier("companion-gallery-position")
                step(1)
            }
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { i in
                        // Keep the outgoing page through deceleration, then release
                        // its image, zoom view and system action presenters. Lazy
                        // stacks can otherwise keep off-screen UIKit controls in AX.
                        ZStack {
                            if i == index || scrolling {
                                page(CompanionGalleryPage(request: request, index: i, selected: i == index, info: $info))
                            }
                        }
                        .containerRelativeFrame(.horizontal)
                        .frame(maxHeight: .infinity)
                        .allowsHitTesting(i == index)
                        .accessibilityHidden(i != index)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .defaultScrollAnchor(initialAnchor, for: .initialOffset)
            .scrollPosition(id: $position, anchor: .top)
            .onScrollPhaseChange { _, phase in scrolling = phase != .idle }
            .scrollDisabled(zoomed)
        }
        .onChange(of: index) { _, next in
            UIAccessibility.post(notification: .pageScrolled, argument: "Image \(next + 1) of \(count)")
        }
        .interactiveDismissDisabled(zoomed)
        .navigationTitle(activeInfo?.title ?? "Image")
        .navigationBarTitleDisplayMode(.inline)
        .companionSheetChrome(kind: .readOnly, dismissIdentifier: "companion-preview-done", onDismiss: close)
    }

    private func step(_ delta: Int) -> some View {
        Button {
            guard !zoomed, (0..<count).contains(index + delta) else { return }
            withAnimation(reduceMotion ? nil : .snappy) { position = index + delta }
        } label: {
            Image(systemName: delta < 0 ? "chevron.backward" : "chevron.forward")
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(zoomed || !(0..<count).contains(index + delta))
        .accessibilityLabel(delta < 0 ? "Previous image" : "Next image")
        .accessibilityIdentifier(delta < 0 ? "companion-gallery-previous" : "companion-gallery-next")
    }
}

struct CompanionGalleryActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(.tint)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.45 : 1)
    }
}
