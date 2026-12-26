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
        XCTAssertEqual(CompanionShareOutboxStore.protectionClass, .completeUntilFirstUserAuthentication)
        XCTAssertTrue(CompanionShareOutboxStore.writingOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        XCTAssertTrue(CompanionShareOutboxStore.writingOptions.contains(.atomic))
        // Foundation may return NSString rather than FileProtectionType. Use an independently
        // protected control to distinguish a simulator without metadata from an unprotected share.
        let control = root.appendingPathComponent("control")
        try Data([1]).write(to: control, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath: control.path)
        func protection(_ url: URL) throws -> String? {
            let raw = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey]
            let value = (raw as? FileProtectionType)?.rawValue ?? raw as? String
            let resource = try url.resourceValues(forKeys: [.fileProtectionKey]).fileProtection?.rawValue
            for reported in [value, resource].compactMap({ $0 }) {
                XCTAssertEqual(reported, FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
            }
            return value ?? resource
        }
        let reference = try protection(control)
        let persisted = try (files + [reader.root.appendingPathComponent("index.json")]).map(protection)
        #if !targetEnvironment(simulator)
        XCTAssertNotNil(reference, "A device must report protection for the control file")
        #endif
        if reference != nil { XCTAssertTrue(persisted.allSatisfy { $0 == reference }) }
        print("SHARE_PROTECTION control=\(reference != nil) reported=\(persisted.compactMap { $0 }.count)/\(persisted.count) atomic=true untilFirstAuth=true")
        XCTAssertTrue(try reader.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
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
