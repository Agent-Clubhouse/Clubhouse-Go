import Testing
import SwiftUI
import UIKit
import UniformTypeIdentifiers
@testable import ClubhouseGo

/// The paste hook on SwiftUI's vertical text field: it offers Paste for images only in the composer it registers.
@Suite(.serialized)
@MainActor struct CompanionComposerPasteTests {
    private struct Field: View {
        var hooked: Bool
        @State private var text: String
        init(hooked: Bool, text: String = "") {
            self.hooked = hooked
            _text = State(initialValue: text)
        }
        var body: some View {
            TextField("Message", text: $text, axis: .vertical)
                .background { if hooked { CompanionComposerPasteHook { providers in providers.map { _ in true } } } }
        }
    }

    private func textView(hooked: Bool, text: String = "") throws -> (UITextView, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        window.rootViewController = UIHostingController(rootView: Field(hooked: hooked, text: text))
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        func find(_ view: UIView) -> UITextView? { (view as? UITextView) ?? view.subviews.firstNonNil(find) }
        let textView = try #require(find(window), "SwiftUI's vertical TextField is a UITextView")
        window.layoutIfNeeded()
        return (textView, window)
    }

    private var paste: Selector { #selector(UIResponder.paste(_:)) }

    private func selectionFixture(text: String = "a\u{1F642}b", selection: NSRange? = nil) throws
        -> (UIWindow, UIWindow?, UIView, UITextView, CompanionComposerPasteHook.HookView, CompanionComposerPasteHook.Coordinator) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIViewController()
        let container = try #require(window.rootViewController?.view)
        let input = UITextView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        input.text = text
        input.selectedRange = selection ?? NSRange(location: text.utf16.count, length: 0)
        let hook = CompanionComposerPasteHook.HookView(frame: input.frame)
        let coordinator = CompanionComposerPasteHook.Coordinator(handle: { _ in [] }, dismissKeyboard: nil)
        hook.coordinator = coordinator
        container.addSubview(input)
        container.addSubview(hook)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        hook.attach()
        return (window, previous, container, input, hook, coordinator)
    }

    @Test func delayedRestorationNeverOverridesNewerNativeCaret() throws {
        let (window, previous, _, input, hook, coordinator) = try selectionFixture()
        defer {
            withExtendedLifetime(coordinator) {}
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }
        input.selectedRange = NSRange(location: 0, length: 0)
        hook.selectionRestoration = .init(draft: input.text, selection: .init(lowerUTF16: 1, upperUTF16: 3))
        hook.attach()
        #expect(input.selectedRange == NSRange(location: 0, length: 0))
        input.selectedRange = NSRange(location: input.text.utf16.count, length: 0)
        hook.attach()
        #expect(input.selectedRange == NSRange(location: 4, length: 0), "Retire, rather than defer, the superseded bookmark")
    }

    @Test func repeatedNativeUpdatesReuseDiscoveryAndReplacementFindsTheNewField() throws {
        let (window, previous, container, input, hook, coordinator) = try selectionFixture()
        defer {
            withExtendedLifetime(coordinator) {}
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }
        let searches = hook.textViewSearchCount
        for _ in 0..<50 {
            input.text += "🙂"
            hook.attach()
            hook.setNeedsLayout(); hook.layoutIfNeeded()
        }
        #expect(hook.textViewSearchCount == searches, "Typing/layout must not walk the UIKit subtree again")
        input.removeFromSuperview()
        let replacement = UITextView(frame: input.frame)
        replacement.text = "New field"
        container.addSubview(replacement)
        hook.attach()
        #expect(hook.textViewSearchCount == searches + 1)
        #expect(replacement.pasteDelegate === coordinator)
        hook.attach()
        #expect(hook.textViewSearchCount == searches + 1)
    }

    @Test func delayedRestorationNeverMovesMarkedTextOrReplaysAfterComposition() throws {
        let (window, previous, _, input, hook, coordinator) = try selectionFixture(
            text: "a\u{4E2D}\u{6587}b", selection: NSRange(location: 3, length: 0))
        defer {
            withExtendedLifetime(coordinator) {}
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }
        #expect(input.becomeFirstResponder())
        input.selectedRange = NSRange(location: 1, length: 2)
        input.setMarkedText("\u{4E2D}\u{6587}", selectedRange: NSRange(location: 2, length: 0))
        #expect(input.markedTextRange != nil)
        #expect(input.selectedRange == NSRange(location: 3, length: 0))
        hook.selectionRestoration = .init(draft: input.text, selection: .init(lowerUTF16: 0, upperUTF16: 1))
        hook.attach()
        #expect(input.markedTextRange != nil)
        #expect(input.selectedRange == NSRange(location: 3, length: 0))
        input.unmarkText()
        input.selectedRange = NSRange(location: 3, length: 0)
        hook.attach()
        #expect(input.selectedRange == NSRange(location: 3, length: 0), "Composition permanently supersedes restoration")
    }

    @Test func movedHookNeverRestoresEitherPreviousOrReplacementField() throws {
        let (window, previous, container, original, hook, coordinator) = try selectionFixture()
        defer {
            withExtendedLifetime(coordinator) {}
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }
        let originalSelection = original.selectedRange
        let nextContainer = UIView(frame: container.bounds)
        container.addSubview(nextContainer)
        let replacement = UITextView(frame: original.frame)
        replacement.text = original.text
        replacement.selectedRange = originalSelection
        nextContainer.addSubview(replacement)
        nextContainer.addSubview(hook)
        hook.selectionRestoration = .init(draft: original.text, selection: .init(lowerUTF16: 1, upperUTF16: 3))
        hook.attach()
        #expect(original.window === window)
        #expect(original.selectedRange == originalSelection)
        #expect(replacement.selectedRange == originalSelection, "A bookmark belongs to the mounted field, not its replacement")
        #expect(replacement.pasteDelegate === coordinator, "Other native hooks follow the current field")
        container.addSubview(hook)
        hook.attach()
        #expect(original.selectedRange == originalSelection, "Moving back must not replay the stale bookmark")
    }

    @Test func reparentedHookDiscoversTheNearerEditorWhileTheOldEditorStaysAlive() throws {
        let (window, previous, root, original, hook, coordinator) = try selectionFixture()
        defer {
            withExtendedLifetime(coordinator) {}
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }
        // Initially the nearest editor lives at the common root, outside the hook's own container.
        let a = UIView(frame: root.bounds), b = UIView(frame: root.bounds)
        root.addSubview(a); root.addSubview(b)
        a.addSubview(hook)
        hook.attach()
        #expect(original.pasteDelegate === coordinator)
        let before = hook.textViewSearchCount
        let replacement = UITextView(frame: original.frame)
        replacement.text = "New owner"
        b.addSubview(replacement)
        b.addSubview(hook)
        hook.attach()
        #expect(original.window === window, "The original overlapping editor must remain alive in the same window/root")
        #expect(original.frame == replacement.frame)
        #expect(replacement.pasteDelegate === coordinator, "Paste and hardware Return must follow the new nearest native owner")
        #expect(hook.textViewSearchCount > before)
        let after = hook.textViewSearchCount
        hook.attach()
        #expect(hook.textViewSearchCount == after, "The new owner is cached after re-discovery")
    }

    @Test func offersPasteForImagesOnlyInTheHookedComposer() throws {
        let (composer, composerWindow) = try textView(hooked: true)
        let (other, otherWindow) = try textView(hooked: false)
        defer { composerWindow.isHidden = true; otherWindow.isHidden = true }
        #expect(type(of: composer) == type(of: other))
        #expect(composer.pasteDelegate is CompanionComposerPasteHook.Coordinator, "Drops on the field go through the hook")
        #expect(other.pasteDelegate == nil)
        let formatting = [#selector(UIResponder.toggleBoldface(_:)), NSSelectorFromString("_showTextFormattingOptions:")]
        #expect(formatting.allSatisfy { !composer.canPerformAction($0, withSender: nil) }, "The composer stays plain text")

        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }
        #expect(composer.canPerformAction(paste, withSender: nil), "The composer offers Paste for an image")
        #expect(!other.canPerformAction(paste, withSender: nil), "Other fields keep UIKit's text-only Paste")

        UIPasteboard.general.string = "words"
        for field in [composer, other] {
            _ = field.becomeFirstResponder()
            #expect(field.canPerformAction(paste, withSender: nil), "Text pastes everywhere")
            _ = field.resignFirstResponder()
        }
    }

    @Test func keyboardAccessibilityActionsOnlyHandleAnEditingComposerAndKeepSelection() throws {
        let (composer, window) = try textView(hooked: true, text: "Keep this selected draft")
        defer { window.isHidden = true }
        let selection = NSRange(location: 5, length: 4)
        composer.selectedRange = selection
        var dismissals = 0
        let coordinator = CompanionComposerPasteHook.Coordinator(handle: { _ in [] }, dismissKeyboard: { [weak composer] in
            dismissals += 1
            composer?.resignFirstResponder()
        })
        CompanionImagePaste.register(composer, coordinator)
        let action = try #require(composer.accessibilityCustomActions?.first { $0.name == "Dismiss Keyboard" })
        let perform = try #require(action.actionHandler)
        #expect(!perform(action), "A stale action must not handle an unfocused field")
        #expect(dismissals == 0)
        #expect(composer.becomeFirstResponder())
        composer.selectedRange = selection
        #expect(perform(action), "Invoke the actual UIKit custom action, not a test-only dismissal")
        #expect(dismissals == 1)
        #expect(!composer.isFirstResponder)
        #expect(composer.text == "Keep this selected draft")
        #expect(composer.selectedRange == selection)
        #expect(composer.becomeFirstResponder())
        #expect(composer.accessibilityPerformEscape(), "Invoke the same native Escape handler used by VoiceOver")
        #expect(dismissals == 2)
        #expect(!composer.isFirstResponder)
        #expect(composer.text == "Keep this selected draft")
        #expect(composer.selectedRange == selection)

        coordinator.dismissKeyboard = nil
        CompanionImagePaste.register(composer, coordinator)
        #expect(!(composer.accessibilityCustomActions ?? []).contains { $0.name == "Dismiss Keyboard" })
        #expect(!composer.accessibilityPerformEscape(), "Outside editing, leave Escape to the original UIKit handler")
        #expect(dismissals == 2)
        let (other, otherWindow) = try textView(hooked: false)
        defer { otherWindow.isHidden = true }
        #expect(!(other.accessibilityCustomActions ?? []).contains { $0.name == "Dismiss Keyboard" })
        #expect(!other.accessibilityPerformEscape(), "The shared native text-view class leaves other fields alone")
    }

    // MARK: - Rich-Text Paste -> Markdown & Paste and Match Style

    private final class DraftBox {
        var text: String
        var imageBatches: [[NSItemProvider]] = []
        init(_ text: String = "") { self.text = text }
    }

    private struct ObservedField: View {
        let box: DraftBox
        var isDisabled: Bool = false
        var returnActions: CompanionComposerPasteHook.ReturnActions? = nil
        @State private var text: String

        init(box: DraftBox, isDisabled: Bool = false, returnActions: CompanionComposerPasteHook.ReturnActions? = nil) {
            self.box = box
            self.isDisabled = isDisabled
            self.returnActions = returnActions
            _text = State(initialValue: box.text)
        }

        var body: some View {
            TextField("Message", text: Binding(
                get: { text },
                set: { text = $0; box.text = $0 }
            ), axis: .vertical)
            .background {
                CompanionComposerPasteHook(
                    handle: { providers in
                        let took = providers.map { CompanionPastedImages.imageType(in: $0.registeredTypeIdentifiers) != nil }
                        let images = zip(providers, took).compactMap { $1 ? $0 : nil }
                        if !images.isEmpty { box.imageBatches.append(images) }
                        return took
                    },
                    returnActions: returnActions,
                    isDisabled: isDisabled
                )
            }
        }
    }

    private func observedComposer(
        initialText: String = "",
        isDisabled: Bool = false,
        returnActions: CompanionComposerPasteHook.ReturnActions? = nil
    ) throws -> (UITextView, DraftBox, UIWindow, UIWindow?) {
        let box = DraftBox(initialText)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        window.rootViewController = UIHostingController(rootView: ObservedField(box: box, isDisabled: isDisabled, returnActions: returnActions))
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        func find(_ view: UIView) -> UITextView? { (view as? UITextView) ?? view.subviews.firstNonNil(find) }
        let textView = try #require(find(window))
        window.layoutIfNeeded()
        return (textView, box, window, previous)
    }

    @Test func pastingRichHTMLConvertsToMarkdownAndUpdatesSwiftUIDraft() throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        let html = "<h2>Heading</h2><p>Hello <strong>world</strong> and <a href=\"https://example.com\">docs</a></p>"
        UIPasteboard.general.setItems([[
            UTType.html.identifier: Data(html.utf8),
            UTType.utf8PlainText.identifier: "Heading\nHello world and docs"
        ]])

        composer.paste(nil)

        let expected = "## Heading\n\nHello **world** and [docs](https://example.com)"
        #expect(composer.text == expected)
        #expect(box.text == expected)
        #expect(composer.allowsEditingTextAttributes, "Re-enables rich text attribute flag so image Paste remains offered")
    }

    @Test func pastingRichRTFConvertsToMarkdownAndUpdatesSwiftUIDraft() throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        let rtf = #"{\rtf1\ansi{\fonttbl{\f0 Helvetica;}}\b Bold\b0  and \i italic\i0}"#
        UIPasteboard.general.setItems([[
            UTType.rtf.identifier: Data(rtf.utf8),
            UTType.utf8PlainText.identifier: "Bold and italic"
        ]])

        composer.paste(nil)

        #expect(composer.text == "**Bold** and *italic*")
        #expect(box.text == "**Bold** and *italic*")
    }

    @Test func pastingRichHTMLReplacesActiveSelectionWithoutTriggeringSlashReturn() throws {
        var slashCompletions = 0
        let actions = CompanionComposerPasteHook.ReturnActions(
            canSubmit: { true },
            submit: {},
            completeSlashCommand: { slashCompletions += 1; return true }
        )
        let (composer, box, window, previous) = try observedComposer(initialText: "Before TARGET after", returnActions: actions)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        #expect(composer.becomeFirstResponder())
        composer.selectedRange = NSRange(location: 7, length: 6) // "TARGET"

        let html = "<ul><li>One</li><li>Two</li></ul>"
        UIPasteboard.general.setItems([[
            UTType.html.identifier: Data(html.utf8),
            UTType.utf8PlainText.identifier: "One\nTwo"
        ]])

        composer.paste(nil)

        #expect(composer.text == "Before - One\n- Two after")
        #expect(box.text == "Before - One\n- Two after")
        #expect(slashCompletions == 0, "Embedded newlines during paste must never fire software Return completion")
    }

    @Test func pasteAndMatchStyleInsertsRawPlainTextAndFormattingActionsStayHidden() throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        let hiddenFormatting: [Selector] = [
            #selector(UIResponder.toggleBoldface(_:)),
            #selector(UIResponder.toggleItalics(_:)),
            #selector(UIResponder.toggleUnderline(_:)),
            #selector(UIResponder.increaseSize(_:)),
            #selector(UIResponder.decreaseSize(_:)),
            #selector(UIResponder.updateTextAttributes(conversionHandler:)),
            NSSelectorFromString("_showTextFormattingOptions:")
        ]
        #expect(hiddenFormatting.allSatisfy { !composer.canPerformAction($0, withSender: nil) })

        let html = "<p><strong>Bold</strong> and <a href=\"https://example.com\">link</a></p>"
        UIPasteboard.general.setItems([[
            UTType.html.identifier: Data(html.utf8),
            UTType.utf8PlainText.identifier: "Bold and link"
        ]])

        composer.pasteAndMatchStyle(nil)

        #expect(composer.text == "Bold and link", "Paste and Match Style must bypass rich-text Markdown conversion")
        #expect(box.text == "Bold and link")
    }

    @Test func voiceLockDisabledRefusesRichPasteAndPasteAndMatchStyle() throws {
        let (composer, box, window, previous) = try observedComposer(initialText: "Locked draft", isDisabled: true)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        let html = "<p><strong>Injected</strong></p>"
        UIPasteboard.general.setItems([[
            UTType.html.identifier: Data(html.utf8),
            UTType.utf8PlainText.identifier: "Injected"
        ]])

        #expect(!composer.canPerformAction(paste, withSender: nil))
        #expect(!composer.canPerformAction(#selector(UIResponder.pasteAndMatchStyle(_:)), withSender: nil))

        composer.paste(nil)
        composer.pasteAndMatchStyle(nil)

        #expect(composer.text == "Locked draft")
        #expect(box.text == "Locked draft")
    }

    @Test func mixedImageAndRichTextPasteHandlesImageAndConvertsRichText() async throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let pngData = try #require(image.pngData())
        let html = "<p>Caption with <em>emphasis</em></p>"
        UIPasteboard.general.setItems([
            [UTType.png.identifier: pngData],
            [UTType.html.identifier: Data(html.utf8), UTType.utf8PlainText.identifier: "Caption with emphasis"]
        ])

        composer.paste(nil)
        // Yield once so the image-handling Task runs on MainActor.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))

        #expect(box.imageBatches.count == 1)
        #expect(box.imageBatches.first?.count == 1)
        #expect(composer.text == "Caption with *emphasis*")
        #expect(box.text == "Caption with *emphasis*")
    }

    @Test func ideSyntaxHighlightedPastePreservesRawPlainText() throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        #expect(composer.becomeFirstResponder())
        let rawCode = "let foo_bar = a * b[0]"
        let html = "<div style=\"font-family: Menlo, monospace; white-space: pre;\"><span style=\"color:#569cd6\">let</span> foo_bar = a * b[0]</div>"
        UIPasteboard.general.setItems([[
            UTType.html.identifier: Data(html.utf8),
            UTType.utf8PlainText.identifier: rawCode
        ]])

        composer.paste(nil)

        #expect(composer.text == rawCode)
        #expect(box.text == rawCode)
    }

    @Test func maliciousHTMLPasteStripsScriptsImagesAndUnsafeLinks() throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        let html = "<script>alert(1)</script><p><b>Safe</b> <a href=\"javascript:alert(1)\">click</a><img src=\"https://evil.example/x.png\"></p>"
        UIPasteboard.general.setItems([[
            UTType.html.identifier: Data(html.utf8),
            UTType.utf8PlainText.identifier: "Safe click"
        ]])

        composer.paste(nil)

        #expect(composer.text == "**Safe** click")
        #expect(box.text == "**Safe** click")
    }

    @Test func undoAfterRichPasteRevertsInsertedMarkdown() throws {
        let (composer, box, window, previous) = try observedComposer(initialText: "Start ")
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        #expect(composer.becomeFirstResponder())
        composer.selectedRange = NSRange(location: 6, length: 0)
        composer.undoManager?.removeAllActions()

        let html = "<p><strong>Bold</strong></p>"
        UIPasteboard.general.setItems([[
            UTType.html.identifier: Data(html.utf8),
            UTType.utf8PlainText.identifier: "Bold"
        ]])

        composer.paste(nil)
        #expect(composer.text == "Start **Bold**")
        #expect(box.text == "Start **Bold**")
        #expect(composer.undoManager?.canUndo == true)

        composer.undoManager?.undo()
        #expect(composer.text == "Start ")
        #expect(box.text == "Start ")
    }

    @Test func htmlOnlyPasteboardValidAndOversizeNeverFallsThroughToUIKit() throws {
        let (composer, box, window, previous) = try observedComposer(initialText: "Keep")
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        #expect(composer.becomeFirstResponder())
        composer.selectedRange = NSRange(location: 4, length: 0)

        // Valid HTML-only pasteboard (no explicit plain-text item) converts cleanly on `paste`.
        UIPasteboard.general.setItems([[UTType.html.identifier: Data("<p> <b>added</b></p>".utf8)]])
        composer.paste(nil)
        #expect(composer.text == "Keep**added**")
        #expect(box.text == "Keep**added**")

        // `pasteAndMatchStyle` on small valid HTML-only pasteboard extracts pure-Swift plain text without WebKit.
        composer.pasteAndMatchStyle(nil)
        #expect(composer.text == "Keep**added**added")
        #expect(box.text == "Keep**added**added")

        // Oversize HTML-only pasteboard (> 256 KiB, no explicit plain text) is a safe no-op on both `paste` and `pasteAndMatchStyle`.
        let oversizeHTML = String(repeating: "<p><b>oversize</b></p>", count: 14_000)
        UIPasteboard.general.setItems([[UTType.html.identifier: Data(oversizeHTML.utf8)]])
        composer.paste(nil)
        composer.pasteAndMatchStyle(nil)
        #expect(composer.text == "Keep**added**added")
        #expect(box.text == "Keep**added**added")
    }

    @Test func htmlOnlyAndRTFOnlyUnformattedPasteAndMatchStyleExtractPlainText() throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        #expect(composer.becomeFirstResponder())

        // HTML-only unformatted prose inserts cleanly on both `paste` and `pasteAndMatchStyle`.
        UIPasteboard.general.setItems([[UTType.html.identifier: Data("<p>Hello there</p>".utf8)]])
        composer.paste(nil)
        #expect(composer.text == "Hello there")
        #expect(box.text == "Hello there")

        composer.text = ""
        composer.pasteAndMatchStyle(nil)
        #expect(composer.text == "Hello there")
        #expect(box.text == "Hello there")

        // RTF-only plain prose and monospace code insert cleanly on both `paste` and `pasteAndMatchStyle`.
        composer.text = ""
        let monoRTF = #"{\rtf1\ansi{\fonttbl\f0\fmodern Menlo;}\f0 let x = a * b}"#
        UIPasteboard.general.setItems([[UTType.rtf.identifier: Data(monoRTF.utf8)]])
        composer.paste(nil)
        #expect(composer.text == "let x = a * b")
        #expect(box.text == "let x = a * b")

        composer.text = ""
        composer.pasteAndMatchStyle(nil)
        #expect(composer.text == "let x = a * b")
        #expect(box.text == "let x = a * b")
    }

    @Test func multiItemPasteboardPreservesAllTextItems() throws {
        let (composer, box, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); UIPasteboard.general.items = [] }

        UIPasteboard.general.setItems([
            [UTType.utf8PlainText.identifier: "First plain"],
            [UTType.html.identifier: Data("<p><strong>Second rich</strong></p>".utf8), UTType.utf8PlainText.identifier: "Second rich"],
            [UTType.utf8PlainText.identifier: "Third plain"]
        ])

        composer.paste(nil)

        let expected = "First plain\n**Second rich**\nThird plain"
        #expect(composer.text == expected)
        #expect(box.text == expected)
    }

    private final class FakeTextPasteItem: NSObject, UITextPasteItem {
        let itemProvider: NSItemProvider
        var localObject: Any? = nil
        var defaultAttributes: [NSAttributedString.Key: Any] = [:]
        var stringResult: String?
        var noResultCalled = false

        init(itemProvider: NSItemProvider) {
            self.itemProvider = itemProvider
        }

        func setResult(string: String) { stringResult = string }
        func setResult(attributedString: NSAttributedString) { stringResult = attributedString.string }
        func setResult(attachment: NSTextAttachment) {}
        func setNoResult() { noResultCalled = true }
        func setDefaultResult() {}
    }

    @Test func dropReChecksVoiceLockAfterAsyncAwait() async throws {
        let (composer, _, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        var coordinatorRef: CompanionComposerPasteHook.Coordinator?
        let coordinator = CompanionComposerPasteHook.Coordinator(
            handle: { providers in
                // Simulate voice-lock engaging while drop handling is awaiting.
                coordinatorRef?.isDisabled = true
                return providers.map { _ in false }
            },
            dismissKeyboard: nil,
            isDisabled: false
        )
        coordinatorRef = coordinator

        let html = Data("<p><b>Dropped</b></p>".utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.html.identifier, visibility: .all) { completion in
            completion(html, nil)
            return nil
        }
        provider.registerObject("Dropped" as NSString, visibility: .all)
        let item = FakeTextPasteItem(itemProvider: provider)

        coordinator.textPasteConfigurationSupporting(composer, transform: item)
        for _ in 0..<50 where !item.noResultCalled && item.stringResult == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(item.noResultCalled, "Drop must abort with setNoResult() when voice-lock engages mid-await")
        #expect(item.stringResult == nil)
    }

    @Test func nonRichURLDropStillInsertsURLString() async throws {
        let (composer, _, window, previous) = try observedComposer()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let coordinator = CompanionComposerPasteHook.Coordinator(
            handle: { providers in providers.map { _ in false } },
            dismissKeyboard: nil,
            isDisabled: false
        )

        let url = try #require(NSURL(string: "https://example.com/a"))
        let provider = NSItemProvider(object: url)
        let item = FakeTextPasteItem(itemProvider: provider)

        coordinator.textPasteConfigurationSupporting(composer, transform: item)
        for _ in 0..<50 where !item.noResultCalled && item.stringResult == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!item.noResultCalled)
        #expect(item.stringResult == "https://example.com/a")
    }

}
