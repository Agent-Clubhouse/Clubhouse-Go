import XCTest
import UniformTypeIdentifiers
@testable import ClubhouseGo

@MainActor final class CompanionShareOutboxTests: XCTestCase {
    private func provider(_ type: UTType, name: String?, data: Data) -> NSItemProvider {
        let item = NSItemProvider()
        item.suggestedName = name
        item.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { reply in
            reply(data, nil)
            return nil
        }
        return item
    }

    func testIntakeAndProtectedRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = NSExtensionItem()
        item.attributedContentText = NSAttributedString(string: "The quoted selection")
        let pdf = Data("%PDF-1.7".utf8)
        let image = Data([137, 80, 78, 71, 13, 10, 26, 10])
        item.attachments = [
            NSItemProvider(object: try XCTUnwrap(NSURL(string: "https://example.org/share"))),
            NSItemProvider(object: "Plain text" as NSString),
            provider(.rtf, name: nil, data: Data(#"{\rtf1\ansi Rich \b text\b0}"#.utf8)),
            provider(.html, name: nil, data: Data("<p>A &amp; B</p><script>private()</script>".utf8)),
            provider(.png, name: "Photo.png", data: image),
            provider(.pdf, name: "Report.pdf", data: pdf),
            provider(.data, name: "Data.bin", data: Data([0, 1, 2]))
        ]
        let draft = try await ShareIntake.read([item], in: root.appendingPathComponent("intake"))
        XCTAssertTrue(draft.text.contains("The quoted selection"))
        XCTAssertTrue(draft.text.contains("https://example.org/share"))
        XCTAssertTrue(draft.text.contains("Plain text"))
        XCTAssertTrue(draft.text.contains("Rich text"))
        XCTAssertTrue(draft.text.contains("A & B"))
        XCTAssertFalse(draft.text.contains("private()"))
        XCTAssertEqual(draft.files.map(\.attachment.filename), ["Photo.png", "Report.pdf", "Data.bin"])
        let target = CompanionShareTarget(id: .init(hostID: "computer", dispatcherAgentID: "agent"),
                                          computer: "Studio", dispatcher: "Dispatcher", online: false)
        let writer = CompanionShareOutboxStore(container: root)
        try await writer.publish([target], paired: ["computer"], resolved: [], preferred: nil)
        let share = try await writer.enqueue(draft, note: "Please review", to: target)
        let reader = CompanionShareOutboxStore(container: root)
        let restored = try await reader.snapshot()
        XCTAssertEqual(restored.items, [share])
        let bytes = try await reader.bytes(share.attachments[1], of: share)
        XCTAssertEqual(bytes, pdf)
        let message = try await reader.message(share)
        XCTAssertEqual(message, "Please review\n\n" + draft.text)
        let folder = reader.root.appendingPathComponent(share.id.uuidString)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 4)
        for url in files + [reader.root.appendingPathComponent("index.json")] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication, url.lastPathComponent)
        }
        try await reader.remove(share.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testRejectsElevenInputsBeforeLoading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = NSExtensionItem()
        item.attachments = (0...10).map { NSItemProvider(object: "\($0)" as NSString) }
        do {
            _ = try await ShareIntake.read([item], in: root)
            XCTFail("Accepted eleven providers")
        } catch CompanionShareIssue.tooMany { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testNoPairingLinkCopied() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = NSExtensionItem()
        item.attachments = [NSItemProvider(object: try XCTUnwrap(NSURL(string: "clubhousego://pair?pin=123456")))]
        do {
            _ = try await ShareIntake.read([item], in: root)
            XCTFail("Accepted pairing URL")
        } catch CompanionShareIssue.privateLink { }
    }
}
