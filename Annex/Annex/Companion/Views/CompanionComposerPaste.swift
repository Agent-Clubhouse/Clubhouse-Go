import SwiftUI
import UIKit
import ObjectiveC

/// Lets the composer take pasted images. SwiftUI's vertical `TextField` is a `UITextView`, which offers Paste only
/// for text unless it edits rich text, so this finds the one it sits behind and registers it: Paste is then offered
/// for images too, and image items go to `handle` while text pastes as before. The same stable native input also
/// handles hardware Return and exposes keyboard dismissal to accessibility while editing. Other text views are untouched.
struct CompanionComposerPasteHook: UIViewRepresentable {
    let handle: @MainActor ([NSItemProvider]) async -> [Bool]
    /// Nil outside editing, so Escape retains UIKit's standard navigation behavior.
    var dismissKeyboard: (@MainActor () -> Void)? = nil
    var selectionRestoration: SelectionRestoration? = nil
    var returnActions: ReturnActions? = nil
    /// When true (e.g. mid-call Dispatcher Chat lock), refuses image/text paste, drop, and hardware Return.
    var isDisabled = false

    struct SelectionRestoration {
        let draft: String
        let selection: CompanionComposerSelection
    }

    struct ReturnActions {
        var canSubmit: @MainActor () -> Bool
        var submit: @MainActor () -> Void
        var completeSlashCommand: @MainActor () -> Bool
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(handle: handle, dismissKeyboard: dismissKeyboard, returnActions: returnActions, isDisabled: isDisabled)
    }

    func makeUIView(context: Context) -> HookView {
        let view = HookView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: HookView, context: Context) {
        context.coordinator.handle = handle
        context.coordinator.dismissKeyboard = dismissKeyboard
        context.coordinator.returnActions = returnActions
        context.coordinator.isDisabled = isDisabled
        view.selectionRestoration = selectionRestoration
        view.attach()
    }

    /// Also the text view's paste delegate, which UIKit calls for drops: images go to `handle`, and text goes in
    /// as plain text rather than the styled text a rich text view would take.
    @MainActor final class Coordinator: NSObject, UITextPasteDelegate {
        var handle: @MainActor ([NSItemProvider]) async -> [Bool]
        var dismissKeyboard: (@MainActor () -> Void)?
        var returnActions: ReturnActions?
        var isDisabled = false
        var returnKey = CompanionComposerReturnKey()
        var handlingHardwareReturn = false
        var pasting = false
        private var pending: [UITextPasteItem] = []

        init(handle: @escaping @MainActor ([NSItemProvider]) async -> [Bool], dismissKeyboard: (@MainActor () -> Void)?,
             returnActions: ReturnActions? = nil, isDisabled: Bool = false) {
            self.handle = handle
            self.dismissKeyboard = dismissKeyboard
            self.returnActions = returnActions
            self.isDisabled = isDisabled
        }

        /// UIKit asks about every item of one drop in a row, so they are handled together on the next turn.
        func textPasteConfigurationSupporting(_ supporting: any UITextPasteConfigurationSupporting, transform item: UITextPasteItem) {
            guard !isDisabled else { item.setNoResult(); return }
            pending.append(item)
            guard pending.count == 1 else { return }
            Task { @MainActor in
                let items = pending
                pending = []
                guard !isDisabled else {
                    for item in items { item.setNoResult() }
                    return
                }
                let used = await handle(items.map(\.itemProvider))
                for (index, item) in items.enumerated() {
                    if index < used.count && used[index] { item.setNoResult() } else { await Self.insertPlainText(item) }
                }
            }
        }

        private static func insertPlainText(_ item: UITextPasteItem) async {
            guard item.itemProvider.canLoadObject(ofClass: NSString.self) else { return item.setNoResult() }
            let text: String? = await withCheckedContinuation { continuation in
                _ = item.itemProvider.loadObject(ofClass: NSString.self) { value, _ in continuation.resume(returning: value as? String) }
            }
            if let text { item.setResult(string: text) } else { item.setNoResult() }
        }
    }

    final class HookView: UIView {
        weak var coordinator: Coordinator?
        private var mountedTextViewID: ObjectIdentifier?
        var selectionRestoration: SelectionRestoration?
        private var restoredSelection = false
        private var initialSelection: NSRange?
        private weak var cachedTextView: UITextView?
        private weak var discoveryRoot: UIView?
        private struct WeakView { weak var view: UIView? }
        private var hookDiscoveryPath: [WeakView] = []
        private var inputDiscoveryPath: [WeakView] = []
        private(set) var textViewSearchCount = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            _ = appearanceRegistration
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() { super.didMoveToWindow(); attach() }
        // A light/dark switch while the chat is open re-matches the keyboard.
        private lazy var appearanceRegistration: Void = {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: HookView, _: UITraitCollection) in view.attach() }
        }()
        override func layoutSubviews() { super.layoutSubviews(); attach() }

        func attach() {
            guard let coordinator, window != nil else { return }
            let current = resolvedTextView()
            if let mountedTextViewID, mountedTextViewID != current.map(ObjectIdentifier.init) {
                restoredSelection = true
            }
            if let textView = current, textView.window === window {
                if mountedTextViewID == nil { mountedTextViewID = ObjectIdentifier(textView) }
                if initialSelection == nil { initialSelection = textView.selectedRange }
                // Newer native editing intent permanently retires a delayed bookmark.
                if textView.selectedRange != initialSelection { restoredSelection = true }
                if textView.markedTextRange != nil { restoredSelection = true }
                CompanionImagePaste.register(textView, coordinator)
                // SwiftUI `.disabled(true)` on a vertical TextField does not always set `UITextView.isEditable = false`
                // on iOS 26; sync editability directly so keyboard/paste/VoiceOver edits are blocked while locked.
                let shouldBeEditable = !coordinator.isDisabled
                if textView.isEditable != shouldBeEditable { textView.isEditable = shouldBeEditable }
                if coordinator.isDisabled, textView.isFirstResponder { textView.resignFirstResponder() }
                if let window { Self.matchKeyboard(textView, to: window.traitCollection.userInterfaceStyle) }
                // iOS 26's vertical TextField ignores non-empty TextSelection writes, even after focus.
                // Restore once, only after the native field contains the byte-identical saved draft.
                if !restoredSelection, let selectionRestoration,
                   selectionRestoration.draft.utf8.elementsEqual(textView.text.utf8) {
                    restoredSelection = true
                    textView.selectedRange = NSRange(selectionRestoration.selection.range(in: textView.text), in: textView.text)
                }
            }
        }

        /// The keyboard follows the system appearance. Left at .default, iOS 26 brought up the light keyboard in dark
        /// mode once the field no longer sat inside a glass effect, though the field and window were both dark.
        /// Set from the window's settled style, never by reloading a live keyboard: reloading while the field was
        /// becoming first responder dismissed the keyboard and dropped keystrokes. A switch applies on next focus.
        /// The field's own style follows too, so the caret, selection and other system colours match the card.
        private static func matchKeyboard(_ textView: UITextView, to style: UIUserInterfaceStyle) {
            let appearance: UIKeyboardAppearance = style == .dark ? .dark : .light
            if textView.keyboardAppearance != appearance { textView.keyboardAppearance = appearance }
            if textView.overrideUserInterfaceStyle != style { textView.overrideUserInterfaceStyle = style }
        }

        /// The nearest text view that overlaps this one, looking a few levels up so it never reaches another screen's field.
        /// The cached target is weak and must still belong to the same overlapping subtree/window.
        /// UIKit can replace or reparent SwiftUI's input; that invalidates discovery, never its one-shot bookmark.
        private func resolvedTextView() -> UITextView? {
            if let textView = cachedTextView, let discoveryRoot,
               textView.window === window,
               Self.matches(hookDiscoveryPath, from: self, through: discoveryRoot),
               Self.matches(inputDiscoveryPath, from: textView, through: discoveryRoot),
               textView.convert(textView.bounds, to: nil).intersects(convert(bounds, to: nil)) {
                return textView
            }
            cachedTextView = nil
            discoveryRoot = nil
            hookDiscoveryPath = []
            inputDiscoveryPath = []
            let found = findTextView()
            cachedTextView = found
            return found
        }

        private func findTextView() -> UITextView? {
            textViewSearchCount += 1
            let frame = convert(bounds, to: nil)
            guard !frame.isEmpty else { return nil }
            var ancestor = superview
            for _ in 0..<6 {
                guard let current = ancestor else { return nil }
                if let match = Self.firstTextView(in: current, overlapping: frame) {
                    discoveryRoot = current
                    hookDiscoveryPath = Self.path(from: self, through: current)
                    inputDiscoveryPath = Self.path(from: match, through: current)
                    return match
                }
                ancestor = current.superview
            }
            return nil
        }

        private static func path(from view: UIView, through root: UIView) -> [WeakView] {
            var result: [WeakView] = [], current: UIView? = view
            while let next = current {
                result.append(.init(view: next))
                if next === root { return result }
                current = next.superview
            }
            return []
        }

        private static func matches(_ path: [WeakView], from view: UIView, through root: UIView) -> Bool {
            guard !path.isEmpty, path.last?.view === root else { return false }
            var current: UIView? = view
            for ancestor in path {
                guard let original = ancestor.view, current === original else { return false }
                current = original.superview
            }
            return true
        }

        private static func firstTextView(in view: UIView, overlapping frame: CGRect) -> UITextView? {
            for subview in view.subviews {
                if let textView = subview as? UITextView {
                    if textView.convert(textView.bounds, to: nil).intersects(frame) { return textView }
                } else if let found = firstTextView(in: subview, overlapping: frame) { return found }
            }
            return nil
        }
    }
}

/// Adds image paste to the text view class SwiftUI uses, once per class. The overrides act only for a registered
/// text view and otherwise call the class's own implementation, so every other field behaves exactly as before.
@MainActor enum CompanionImagePaste {
    private static var key: UInt8 = 0
    private static var patched: Set<ObjectIdentifier> = []

    static func register(_ textView: UITextView, _ coordinator: CompanionComposerPasteHook.Coordinator) {
        objc_setAssociatedObject(textView, &key, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // UIKit offers Paste for images only in a text view that edits rich text. The composer stays plain:
        // formatting actions are hidden below, and everything but images pastes with rich text off.
        if !textView.allowsEditingTextAttributes { textView.allowsEditingTextAttributes = true }
        if textView.pasteDelegate == nil { textView.pasteDelegate = coordinator }
        // Native equivalents of SwiftUI's named action and .escape. Unlike a conditional modifier around
        // TextField, updating these doesn't replace the field (and its selection) when focus changes.
        let actionName = String(localized: "Dismiss Keyboard")
        let actions = textView.accessibilityCustomActions ?? []
        let hasDismissAction = actions.contains { $0.name == actionName }
        if coordinator.dismissKeyboard != nil, !hasDismissAction {
            let action = UIAccessibilityCustomAction(name: actionName) { [weak textView] _ in
                guard let textView, textView.isFirstResponder,
                      let dismiss = Self.coordinator(for: textView)?.dismissKeyboard else { return false }
                dismiss()
                return true
            }
            textView.accessibilityCustomActions = actions + [action]
        } else if coordinator.dismissKeyboard == nil, hasDismissAction {
            let remaining = actions.filter { $0.name != actionName }
            textView.accessibilityCustomActions = remaining.isEmpty ? nil : remaining
        }
        var type: AnyClass = object_getClass(textView) ?? UITextView.self
        // Key-value observing swaps in a temporary subclass; patch the real one.
        if NSStringFromClass(type).hasPrefix("NSKVONotifying_"), let base = class_getSuperclass(type) { type = base }
        guard type != UITextView.self, patched.insert(ObjectIdentifier(type)).inserted else { return }
        patchCanPerformAction(type)
        patchPaste(type)
        patchAccessibilityEscape(type)
        patchHardwareReturn(type)
        patchSoftwareReturn(type)
        patchTypingProbe(type)
    }

    /// Rich text actions the composer never offers.
    private static let formatting: Set<Selector> = [
        #selector(UIResponder.toggleBoldface(_:)), #selector(UIResponder.toggleItalics(_:)), #selector(UIResponder.toggleUnderline(_:)),
        #selector(UIResponder.increaseSize(_:)), #selector(UIResponder.decreaseSize(_:)),
        #selector(UIResponder.updateTextAttributes(conversionHandler:)), #selector(UIResponder.pasteAndMatchStyle(_:)),
        // The edit menu's Format item.
        NSSelectorFromString("_showTextFormattingOptions:")
    ]

    private static func coordinator(for textView: UITextView) -> CompanionComposerPasteHook.Coordinator? {
        objc_getAssociatedObject(textView, &key) as? CompanionComposerPasteHook.Coordinator
    }

    private static func patchCanPerformAction(_ type: AnyClass) {
        typealias Function = @convention(c) (AnyObject, Selector, Selector, Any?) -> Bool
        let selector = #selector(UIResponder.canPerformAction(_:withSender:))
        guard let method = class_getInstanceMethod(type, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
        let block: @convention(block) (AnyObject, Selector, Any?) -> Bool = { object, action, sender in
            if let textView = object as? UITextView, let coordinator = MainActor.assumeIsolated({ coordinator(for: textView) }) {
                if formatting.contains(action) { return false }
                if action == #selector(UIResponder.paste(_:)) {
                    let decision: Bool? = MainActor.assumeIsolated {
                        if coordinator.isDisabled { return false }
                        // Only detection such as `hasImages` works on another app's pasteboard before the person pastes.
                        if textView.isEditable && UIPasteboard.general.hasImages { return true }
                        return nil
                    }
                    if let decision { return decision }
                }
            }
            return original(object, selector, action, sender)
        }
        replace(selector, in: type, method: method, with: imp_implementationWithBlock(block))
    }

    private static func patchPaste(_ type: AnyClass) {
        typealias Function = @convention(c) (AnyObject, Selector, Any?) -> Void
        let selector = #selector(UIResponder.paste(_:))
        guard let method = class_getInstanceMethod(type, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
        let block: @convention(block) (AnyObject, Any?) -> Void = { object, sender in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let textView = object as? UITextView, let coordinator = coordinator(for: textView) else { return false }
                if coordinator.isDisabled || !textView.isEditable { return true }
                guard UIPasteboard.general.hasImages else { return false }
                // Reading the pasteboard here is the person's own paste, so iOS doesn't ask for permission.
                let providers = UIPasteboard.general.itemProviders
                let images = providers.filter { CompanionPastedImages.imageType(in: $0.registeredTypeIdentifiers) != nil }
                guard !images.isEmpty else { return false }
                let handle = coordinator.handle
                Task { @MainActor in _ = await handle(images) }
                // Text items pasted alongside the images still go into the field.
                return images.count == providers.count
            }
            guard !handled else { return }
            MainActor.assumeIsolated {
                guard let textView = object as? UITextView, let coordinator = coordinator(for: textView) else { return original(object, selector, sender) }
                coordinator.pasting = true
                defer { coordinator.pasting = false }
                textView.allowsEditingTextAttributes = false
                original(object, selector, sender)
                textView.allowsEditingTextAttributes = true
            }
        }
        replace(selector, in: type, method: method, with: imp_implementationWithBlock(block))
    }

    private static func patchAccessibilityEscape(_ type: AnyClass) {
        typealias Function = @convention(c) (AnyObject, Selector) -> Bool
        let selector = #selector(NSObject.accessibilityPerformEscape)
        guard let method = class_getInstanceMethod(type, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
        let block: @convention(block) (AnyObject) -> Bool = { object in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let textView = object as? UITextView, textView.isFirstResponder,
                      let dismiss = coordinator(for: textView)?.dismissKeyboard else { return false }
                dismiss()
                return true
            }
            return handled || original(object, selector)
        }
        replace(selector, in: type, method: method, with: imp_implementationWithBlock(block))
    }

    private static func isReturn(_ press: UIPress) -> Bool {
        press.key?.keyCode == .keyboardReturnOrEnter || press.key?.keyCode == .keypadEnter
    }

    /// UIPress.key exists only for hardware keyboards. Keep SwiftUI's native input and delegate.
    private static func patchHardwareReturn(_ type: AnyClass) {
        typealias Function = @convention(c) (AnyObject, Selector, NSSet, UIPressesEvent?) -> Void
        let selectors = [
            #selector(UIResponder.pressesBegan(_:with:)),
            #selector(UIResponder.pressesEnded(_:with:)),
            #selector(UIResponder.pressesCancelled(_:with:))
        ]
        for selector in selectors {
            guard let method = class_getInstanceMethod(type, selector) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
            let block: @convention(block) (AnyObject, NSSet, UIPressesEvent?) -> Void = { object, nativePresses, event in
                guard let presses = nativePresses as? Set<UIPress> else { return original(object, selector, nativePresses, event) }
                let remaining = MainActor.assumeIsolated { () -> Set<UIPress> in
                    guard let textView = object as? UITextView, let coordinator = coordinator(for: textView),
                          let actions = coordinator.returnActions else { return presses }
                    return Set(presses.filter { press in
                        guard isReturn(press), let key = press.key else { return true }
                        let physicalKey: CompanionComposerReturnKey.Key = key.keyCode == .keypadEnter ? .keypadEnter : .returnOrEnter
                        if selector != selectors[0] { return coordinator.returnKey.ended(key: physicalKey) }
                        guard !coordinator.isDisabled, textView.isFirstResponder, textView.isEditable, textView.isUserInteractionEnabled else { return true }
                        let modifiers = key.modifierFlags.subtracting([.alphaShift, .numericPad])
                        switch coordinator.returnKey.began(key: physicalKey, shift: modifiers.contains(.shift),
                            otherModifiers: !modifiers.subtracting(.shift).isEmpty,
                            markedText: textView.markedTextRange != nil, canSubmit: actions.canSubmit()) {
                        case .system: return true
                        case .consume: return false
                        case .submit: actions.submit(); return false
                        case .newline:
                            let selection = textView.selectedRange
                            let text = (textView.text ?? "") as NSString
                            guard selection.location != NSNotFound, NSMaxRange(selection) <= text.length else { return true }
                            coordinator.handlingHardwareReturn = true
                            defer { coordinator.handlingHardwareReturn = false }
                            textView.insertText("\n")
                            return false
                        }
                    })
                }
                if !remaining.isEmpty {
                    MainActor.assumeIsolated {
                        guard let textView = object as? UITextView, let coordinator = coordinator(for: textView) else {
                            return original(object, selector, remaining as NSSet, event)
                        }
                        coordinator.handlingHardwareReturn = true
                        defer { coordinator.handlingHardwareReturn = false }
                        original(object, selector, remaining as NSSet, event)
                    }
                }
            }
            replace(selector, in: type, method: method, with: imp_implementationWithBlock(block))
        }
        typealias Resign = @convention(c) (AnyObject, Selector) -> Bool
        let selector = #selector(UIResponder.resignFirstResponder)
        guard let method = class_getInstanceMethod(type, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: Resign.self)
        let block: @convention(block) (AnyObject) -> Bool = { object in
            let resigned = original(object, selector)
            if resigned {
                MainActor.assumeIsolated {
                    if let textView = object as? UITextView { coordinator(for: textView)?.returnKey = .init() }
                }
            }
            return resigned
        }
        replace(selector, in: type, method: method, with: imp_implementationWithBlock(block))
    }

    /// Complete only a single software Return being delivered now, never a binding edit or undo/redo replay.
    private static func patchSoftwareReturn(_ type: AnyClass) {
        typealias Function = @convention(c) (AnyObject, Selector, String) -> Void
        let selector = #selector(UIKeyInput.insertText(_:))
        guard let method = class_getInstanceMethod(type, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
        let block: @convention(block) (AnyObject, String) -> Void = { object, text in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard text == "\n", let textView = object as? UITextView,
                      textView.isFirstResponder, textView.isEditable, textView.isUserInteractionEnabled,
                      textView.markedTextRange == nil, textView.undoManager?.isUndoing != true,
                      textView.undoManager?.isRedoing != true, let coordinator = coordinator(for: textView),
                      !coordinator.handlingHardwareReturn, !coordinator.pasting else { return false }
                return coordinator.returnActions?.completeSlashCommand() == true
            }
            if !handled { original(object, selector, text) }
        }
        replace(selector, in: type, method: method, with: imp_implementationWithBlock(block))
    }

    #if DEBUG
    /// #234: preview-only numeric diagnostics distinguish input delivery from composer/binding rollback.
    static let tracesPreviewTyping = ProcessInfo.processInfo.environment["CLUBHOUSE_PREVIEW_TYPING_PROBE"] == "1"
        && ProcessInfo.processInfo.arguments.contains("--companion-preview")
    private static func patchTypingProbe(_ type: AnyClass) {
        guard tracesPreviewTyping else { return }
        typealias Function = @convention(c) (AnyObject, Selector, String) -> Void
        let selector = #selector(UIKeyInput.insertText(_:))
        guard let method = class_getInstanceMethod(type, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
        let block: @convention(block) (AnyObject, String) -> Void = { object, text in
            original(object, selector, text)
            MainActor.assumeIsolated {
                if let view = object as? UITextView {
                    print("COMPOSER_INPUT input=\(text.utf16.count) length=\(view.text.utf16.count) focused=\(view.isFirstResponder)")
                }
            }
        }
        replace(selector, in: type, method: method, with: imp_implementationWithBlock(block))
    }
    #else
    private static func patchTypingProbe(_ type: AnyClass) {}
    #endif

    /// Adds the override to the class itself, or replaces its own implementation if it already has one.
    private static func replace(_ selector: Selector, in type: AnyClass, method: Method, with implementation: IMP) {
        if !class_addMethod(type, selector, implementation, method_getTypeEncoding(method)) {
            method_setImplementation(method, implementation)
        }
    }
}

