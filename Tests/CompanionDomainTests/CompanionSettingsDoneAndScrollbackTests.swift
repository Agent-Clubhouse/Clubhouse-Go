import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

struct CompanionSettingsDoneAndScrollbackTests {
    private func settings() throws -> CompanionAgentSettings {
        var settings = try CompanionAgentSettings(json: try ContractFixtures.body("agent-settings.json"))
        settings.name = .init(value: "river", editable: .always)
        settings.emoji = .init(value: nil, editable: .always)
        return settings
    }

    @Test func closingTheSettingsSavesWhatWasTypedButNotReturned() throws {
        let settings = try settings()
        let both = CompanionIdentityDrafts(name: " brook ", emoji: "🌊").pendingChange(for: settings)
        #expect(both == CompanionSettingsChange(name: "brook", emoji: .set("🌊")))
        #expect(CompanionIdentityDrafts(name: "river", emoji: "").pendingChange(for: settings) == nil, "Nothing was typed")
    }

    @Test func closingSavesOnlyWhatReturnWouldSave() throws {
        var settings = try settings()
        #expect(CompanionIdentityDrafts(name: "  ", emoji: String(repeating: "🌊", count: 9)).pendingChange(for: settings) == nil)
        settings.emoji.value = "🌊"
        #expect(CompanionIdentityDrafts(name: "river", emoji: "").pendingChange(for: settings) == CompanionSettingsChange(emoji: .clear))
        settings.name.editable = .never
        settings.emoji.editable = .never
        #expect(CompanionIdentityDrafts(name: "brook", emoji: "").pendingChange(for: settings) == nil)
    }

    private func screen(lines: Int) -> CompanionTerminalScreen {
        var screen = CompanionTerminalScreen(cols: 40, rows: 5)
        screen.feed((0..<lines).map { "line \($0)" }.joined(separator: "\r\n"))
        return screen
    }

    @Test func oneChangedLineIsOneLineEdit() {
        var screen = screen(lines: 500)
        let shown = screen.renderedLines(showCursor: false)
        screen.feed("\u{1B}[2;1Hchanged")
        let next = screen.renderedLines(showCursor: false)
        let changed = shown.count - 4
        #expect(CompanionTerminalLineEdit.edits(from: shown, to: next) == [.init(old: changed..<changed + 1, new: changed..<changed + 1)])
        #expect(CompanionTerminalLineEdit.edits(from: next, to: next).isEmpty)
    }

    @Test func scrollingAFullScrollbackTrimsTheTopAndAppends() {
        var screen = screen(lines: CompanionTerminalScreen.scrollbackLimit + 5)
        let shown = screen.renderedLines(showCursor: false)
        screen.feed("\r\nnewest")
        let next = screen.renderedLines(showCursor: false)
        #expect(next.count == shown.count)
        #expect(CompanionTerminalLineEdit.edits(from: shown, to: next)
            == [.init(old: 0..<1, new: 0..<0), .init(old: shown.count - 1..<shown.count - 1, new: next.count - 1..<next.count)])
    }
}
