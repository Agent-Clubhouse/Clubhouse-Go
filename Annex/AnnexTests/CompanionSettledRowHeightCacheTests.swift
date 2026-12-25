import SwiftUI
import XCTest
@testable import ClubhouseGo

@MainActor final class CompanionSettledRowHeightCacheTests: CompanionSettledHostTestCase {
    /// Exercise real scope extraction, SwiftUI layout values and the synchronous thumbnail path.
    /// No window, WebKit fetch, scheduled thumbnail task or run-loop turn between the two layouts.
    func testVisibleCachedChipOnPromotionMatchesFreshHost() throws {
        let section = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
        let target = CompanionPreviewService.target
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let expansion = store.transcriptExpansion(for: target)
        let visibility = CompanionTranscriptViewportVisibility()
        let bytes = Self.makeSolidBMP(red: 235, green: 20, blue: 20)
        var presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in })
        presenter.fileStats = [CompanionRawPath("report.html")]
        presenter.cachedHTMLThumbnail = { _, _ in bytes }
        let environment = CompanionSettledEnvironmentSnapshot(
            colorScheme: .light, dynamicTypeSize: .large, reduceMotion: false, legibilityWeight: nil,
            layoutDirection: .leftToRight, scenePhase: .active, palette: .init(theme: .clubhouse, dark: false),
            contentPresenter: presenter, fullEventPresenter: nil, markdownBlockPresenter: nil,
            senderResolver: .init(agents: []), performanceCounterID: nil, openURLRelayID: nil
        )
        func input(_ visibility: CompanionTranscriptViewportVisibility) -> CompanionSettledHostInput {
            .init(revision: section.revision, cache: section, store: store, expansion: expansion,
                  frameSink: CompanionLayoutFrameSink(), environment: environment,
                  refs: .init(invalidator: CompanionSettledLayoutInvalidator(), viewportVisibility: visibility))
        }

        var rows: [CompanionTimelineRow] = [
            .item(.message(.init(id: "report", role: .assistant, text: "Inspect `report.html`."))),
            .item(.message(.init(id: "below", role: .assistant, text: "Below the preview.")))
        ]
        func rebuild() {
            _ = section.update(
                entries: CompanionTimelineEntry.entries(for: rows), removesLeadingTopPadding: true,
                hintRowID: nil, queuePositions: [:], target: target, entryCapabilities: [],
                entryState: .init(canRetry: false, canRemoveQueued: false, canRespond: false,
                                  persistentApprovals: false, hostName: nil, richContentAvailable: true,
                                  richContentUnavailableMessage: "", recoveryIsVisible: false)
            )
        }

        rebuild()
        let report = try XCTUnwrap(section.rowSnapshots["message:report"])
        let below = try XCTUnwrap(section.rowSnapshots["message:below"]?.settledHeightKey)
        XCTAssertNil(report.settledHeightKey)
        let token = visibility.token(for: report.id)
        XCTAssertFalse(token.isVisible)
        let host = CompanionSettledHostViewController(input(visibility))
        defer { host.teardown() }
        let initial = host.measureSize(forWidth: 360)
        XCTAssertGreaterThan(initial.height, 0)

        rows.append(.item(.notice(id: "promoted", text: "Promoted")))
        rebuild()
        XCTAssertEqual(section.rowSnapshots[report.id]?.revision, report.revision)
        XCTAssertEqual(section.rowSnapshots[below.id]?.settledHeightKey, below)
        token.isVisible = true
        host.update(input(visibility))
        let promoted = host.measureSize(forWidth: 360)

        let fresh = CompanionSettledHostViewController(input(visibility))
        let hidden = CompanionSettledHostViewController(input(CompanionTranscriptViewportVisibility()))
        defer { fresh.teardown(); hidden.teardown() }
        let visibleHeight = fresh.measureSize(forWidth: 360).height
        XCTAssertGreaterThan(visibleHeight, hidden.measureSize(forWidth: 360).height + 60)
        XCTAssertEqual(promoted.height, visibleHeight, accuracy: 0.5)
    }
}
