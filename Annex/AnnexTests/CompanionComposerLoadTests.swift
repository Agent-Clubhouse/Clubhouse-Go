import XCTest
import SwiftUI
import UIKit
import ObjectiveC
@testable import ClubhouseGo

/// Uses UIKit input directly to distinguish composer/binding loss from synthesized keyboard delivery.
@MainActor final class CompanionComposerLoadTests: XCTestCase {
    /// Scoped to this test: observes lifecycle/ownership without refocusing or replacing the native editor.
    @MainActor private final class FocusDiagnostics: NSObject {
        weak var window: UIWindow?
        weak var input: UITextView?
        private let started = ContinuousClock.now
        private var reportedLoss = false
        private var reportedEndEditing = false
        var focusLosses = 0
        var stage = "setup"
        private var mutationPatches: [(Method, IMP, IMP)] = []
        private var mutationSamples = 0
        private var reportedBackwardSelection = false
        private var focusTransitionSamples = 0
        private var caretMismatchSamples = 0
        private var inputTraitSamples = 0
        private var unfocusedInputTraitSamples = 0
        private var stepSamples = 0
        private var reportedFocusedTraitCallStack = false
        private var reportedFocusedTraitStack = false

        init(window: UIWindow) {
            self.window = window
            super.init()
            for name in [UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification,
                         UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification,
                         UIScene.didActivateNotification, UIScene.willDeactivateNotification,
                         UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
                         UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(notified(_:)), name: name, object: nil)
            }
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            for (method, original, replacement) in mutationPatches.reversed() {
                method_setImplementation(method, original)
                imp_removeBlock(replacement)
            }
            mutationPatches = []
        }

        /// Diagnostic-only forwarding overrides. No refocus, selection, text or delegate writes.
        func traceNativeMutations(of input: UITextView) {
            let type: AnyClass = object_getClass(input) ?? UITextView.self
            func install(_ name: String, make: (Selector, IMP) -> IMP) {
                let selector = NSSelectorFromString(name)
                guard let inherited = class_getInstanceMethod(type, selector) else { return }
                let original = method_getImplementation(inherited)
                let replacement = make(selector, original)
                if !class_addMethod(type, selector, replacement, method_getTypeEncoding(inherited)) {
                    method_setImplementation(inherited, replacement)
                }
                if let installed = class_getInstanceMethod(type, selector) {
                    mutationPatches.append((installed, original, replacement))
                }
            }
            for name in ["setText:", "setAttributedText:", "setSelectedTextRange:"] {
                install(name) { selector, original in
                    let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void).self)
                    let block: @convention(block) (AnyObject, AnyObject?) -> Void = { [weak self] object, value in
                        MainActor.assumeIsolated {
                            let view = object as? UITextView
                            let before = view?.selectedRange
                            let length = view?.text.utf16.count ?? 0
                            call(object, selector, value)
                            if let view, view === self?.input { self?.mutation(name, before: before, previousLength: length, view: view) }
                        }
                    }
                    return imp_implementationWithBlock(block)
                }
            }
            install("setSelectedRange:") { selector, original in
                let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, NSRange) -> Void).self)
                let block: @convention(block) (AnyObject, NSRange) -> Void = { [weak self] object, range in
                    MainActor.assumeIsolated {
                        let view = object as? UITextView
                        let before = view?.selectedRange
                        let length = view?.text.utf16.count ?? 0
                        call(object, selector, range)
                        if let view, view === self?.input { self?.mutation("setSelectedRange:", before: before, previousLength: length, view: view) }
                    }
                }
                return imp_implementationWithBlock(block)
            }
            // Keyboard failures can follow trait reconfiguration without a text/selection write.
            // Trace public setters only, forwarding exactly once and restoring every IMP in stop().
            for name in ["setKeyboardAppearance:", "setOverrideUserInterfaceStyle:"] {
                install(name) { selector, original in
                    let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, Int) -> Void).self)
                    let block: @convention(block) (AnyObject, Int) -> Void = { [weak self] object, value in
                        MainActor.assumeIsolated {
                            guard let self, let view = object as? UITextView, view === self.input else { return call(object, selector, value) }
                            let before = name == "setKeyboardAppearance:" ? view.keyboardAppearance.rawValue : view.overrideUserInterfaceStyle.rawValue
                            let focused = view.isFirstResponder
                            call(object, selector, value)
                            let after = name == "setKeyboardAppearance:" ? view.keyboardAppearance.rawValue : view.overrideUserInterfaceStyle.rawValue
                            self.inputTrait(name, before: String(before), requested: String(value), after: String(after), wasFocused: focused, view: view)
                        }
                    }
                    return imp_implementationWithBlock(block)
                }
            }
            install("setAllowsEditingTextAttributes:") { selector, original in
                let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)
                let block: @convention(block) (AnyObject, Bool) -> Void = { [weak self] object, value in
                    MainActor.assumeIsolated {
                        guard let self, let view = object as? UITextView, view === self.input else { return call(object, selector, value) }
                        let before = view.allowsEditingTextAttributes
                        let focused = view.isFirstResponder
                        call(object, selector, value)
                        self.inputTrait("setAllowsEditingTextAttributes:", before: String(before), requested: String(value), after: String(view.allowsEditingTextAttributes), wasFocused: focused, view: view)
                    }
                }
                return imp_implementationWithBlock(block)
            }
            install("reloadInputViews") { selector, original in
                let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector) -> Void).self)
                let block: @convention(block) (AnyObject) -> Void = { [weak self] object in
                    MainActor.assumeIsolated {
                        guard let self, let view = object as? UITextView, view === self.input else { return call(object, selector) }
                        let focused = view.isFirstResponder
                        call(object, selector)
                        self.inputTrait("reloadInputViews", before: "-", requested: "-", after: "-", wasFocused: focused, view: view)
                    }
                }
                return imp_implementationWithBlock(block)
            }
            for name in ["becomeFirstResponder", "resignFirstResponder"] {
                install(name) { selector, original in
                    let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
                    let block: @convention(block) (AnyObject) -> Bool = { [weak self] object in
                        MainActor.assumeIsolated {
                            guard let self, let view = object as? UITextView, view === self.input else {
                                return call(object, selector)
                            }
                            let before = view.selectedRange
                            let length = view.text.utf16.count
                            let result = call(object, selector)
                            if self.focusTransitionSamples < 16 {
                                self.focusTransitionSamples += 1
                                print("COMPOSER_SELECTION focus=\(name) stage=\(self.stage) before=\(before) after=\(view.selectedRange) oldLength=\(length) length=\(view.text.utf16.count) result=\(result)")
                                if before != view.selectedRange {
                                    print("COMPOSER_SELECTION focusMutationStack=\(Thread.callStackSymbols.prefix(20).joined(separator: " | "))")
                                }
                            }
                            return result
                        }
                    }
                    return imp_implementationWithBlock(block)
                }
            }
        }

        private func inputTrait(_ name: String, before: String, requested: String, after: String, wasFocused: Bool, view: UITextView) {
            if wasFocused {
                guard inputTraitSamples < 28 else { return }; inputTraitSamples += 1
            } else {
                guard unfocusedInputTraitSamples < 4 else { return }; unfocusedInputTraitSamples += 1
            }
            print("COMPOSER_INPUT_TRAIT event=\(name) stage=\(stage) before=\(before) requested=\(requested) after=\(after) wasFocused=\(wasFocused) focused=\(view.isFirstResponder) range=\(view.selectedRange) length=\(view.text.utf16.count)")
            if wasFocused, !reportedFocusedTraitCallStack {
                reportedFocusedTraitCallStack = true
                print("COMPOSER_INPUT_TRAIT firstFocusedCallStack=\(Thread.callStackSymbols.prefix(20).joined(separator: " | "))")
            }
            if wasFocused, !reportedFocusedTraitStack, before != after || name == "reloadInputViews" {
                reportedFocusedTraitStack = true
                print("COMPOSER_INPUT_TRAIT firstFocusedChangeStack=\(Thread.callStackSymbols.prefix(20).joined(separator: " | "))")
            }
        }

        func step(_ index: Int, apply: Duration, input: Duration, layout: Duration, settle: Duration) {
            let durations = [apply, input, layout, settle].map { duration in
                Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
            }
            guard stepSamples < 20, index < 8 || durations.contains(where: { $0 > 100 }) else { return }
            stepSamples += 1
            print("COMPOSER_STEP index=\(index) applyMs=\(durations[0]) inputMs=\(durations[1]) layoutMs=\(durations[2]) settleMs=\(durations[3])")
        }

        private func mutation(_ name: String, before: NSRange?, previousLength: Int, view: UITextView) {
            guard let before, before != view.selectedRange else { return }
            let backward = view.text.utf16.count >= previousLength && view.selectedRange.location < before.location
            if mutationSamples < 24 || (backward && !reportedBackwardSelection) {
                mutationSamples += 1
                print("COMPOSER_SELECTION event=\(name) stage=\(stage) before=\(before) after=\(view.selectedRange) oldLength=\(previousLength) length=\(view.text.utf16.count) focused=\(view.isFirstResponder)")
            }
            if backward && !reportedBackwardSelection {
                reportedBackwardSelection = true
                print("COMPOSER_SELECTION firstBackwardStack=\(Thread.callStackSymbols.prefix(18).joined(separator: " | "))")
            }
        }

        func observeCaret(expectedLength: Int) {
            guard let input, caretMismatchSamples < 24,
                  input.selectedRange != NSRange(location: expectedLength, length: 0) || !input.isFirstResponder else { return }
            caretMismatchSamples += 1
            print("COMPOSER_SELECTION observed stage=\(stage) range=\(input.selectedRange) length=\(input.text.utf16.count) expectedLength=\(expectedLength) focused=\(input.isFirstResponder)")
        }

        @objc private func notified(_ note: Notification) {
            if let textView = note.object as? UITextView, textView !== input { return }
            if let scene = note.object as? UIWindowScene, scene !== window?.windowScene { return }
            snapshot("native-\(note.name.rawValue)", eventIsFixtureWindow: (note.object as? UIWindow) === window)
            if note.name == UITextView.textDidEndEditingNotification, !reportedEndEditing {
                reportedEndEditing = true
                // This is the synchronous notification delivery stack, not necessarily the resign call site.
                print("COMPOSER_FOCUS endEditingNotificationStack=\(Thread.callStackSymbols.prefix(24).joined(separator: " | "))")
            }
        }

        func snapshot(_ event: String, eventIsFixtureWindow: Bool = false) {
            guard let window else { return }
            let scene = window.windowScene
            func responder(in view: UIView) -> UIView? {
                view.isFirstResponder ? view : view.subviews.lazy.compactMap { responder(in: $0) }.first
            }
            let current = scene?.windows.lazy.compactMap { responder(in: $0) }.first
            let elapsed = started.duration(to: .now).components
            let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            print("COMPOSER_FOCUS event=\(event) elapsedMs=\(milliseconds) nativeFocused=\(input?.isFirstResponder ?? false) selectedRange=\(String(describing: input?.selectedRange)) length=\(input?.text.utf16.count ?? 0) inputInFixture=\(input?.window === window) inputHasSuperview=\(input?.superview != nil) fixtureKey=\(window.isKeyWindow) fixtureHidden=\(window.isHidden) rootMounted=\(window.rootViewController?.viewIfLoaded?.window === window) sceneState=\(scene?.activationState.rawValue ?? -1) applicationState=\(UIApplication.shared.applicationState.rawValue) visibleWindows=\(scene?.windows.filter { !$0.isHidden }.count ?? 0) keyWindows=\(scene?.windows.filter(\.isKeyWindow).count ?? 0) responderIsInput=\(input != nil && current === input) responderClass=\(current.map { String(describing: type(of: $0)) } ?? "none") eventIsFixtureWindow=\(eventIsFixtureWindow)")
        }

        func observeFocus(_ focused: Bool, stage: String) {
            guard !focused else { return }
            focusLosses += 1
            if !reportedLoss {
                reportedLoss = true
                snapshot("first-observed-loss-\(stage)")
                print("COMPOSER_FOCUS firstObservedLossStack=\(Thread.callStackSymbols.prefix(16).joined(separator: " | "))")
            }
        }
    }

    func testTypedCharactersSurviveStreamingAndComposerLayoutChanges() async throws {
        try await Task.sleep(for: .seconds(2))
        let service = CompanionPreviewService(showsLongReply: true)
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let diagnostics = FocusDiagnostics(window: window)
        let previousFocusProbe = CompanionComposerFocusProbe.record
        CompanionComposerFocusProbe.record = { event, current, focused in
            guard current == target else { return }
            diagnostics.snapshot("swiftui-\(event.rawValue)-\(focused)")
        }
        defer {
            diagnostics.snapshot("teardown")
            diagnostics.stop()
            CompanionComposerFocusProbe.record = previousFocusProbe
            window.isHidden = true; window.rootViewController = nil
            originalKeyWindow?.makeKey()
        }
        window.frame = scene.screen.bounds
        let controller = UIHostingController(rootView: NavigationStack { CompanionConversationView(store: store, agent: agent) })
        window.rootViewController = controller; window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(400))
        func find(_ view: UIView) -> UITextView? { (view as? UITextView) ?? view.subviews.lazy.compactMap(find).first }
        let input = try XCTUnwrap(find(window))
        diagnostics.input = input
        diagnostics.traceNativeMutations(of: input)
        diagnostics.snapshot("before-native-focus")
        XCTAssertTrue(input.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(400))
        diagnostics.snapshot("after-native-focus-settle")
        let text = "Still here\nStreaming characters remain in the draft."
        var expected = ""
        var retainedAll = true
        for (index, character) in text.enumerated() {
            let applyStart = ContinuousClock.now
            diagnostics.stage = "stream-\(index)"
            store.apply(.upsert(target, .message(.init(id: "typing-stream", role: .assistant,
                text: String(repeating: "Stream **chunk**. ", count: index + 1), isStreaming: true)), sequence: 100 + index))
            let inputStart = ContinuousClock.now
            diagnostics.stage = "insert-\(index)"
            input.insertText(String(character)); expected.append(character)
            let layoutStart = ContinuousClock.now
            diagnostics.stage = "layout-\(index)"
            window.layoutIfNeeded()
            let settleStart = ContinuousClock.now
            diagnostics.stage = "settle-\(index)"
            try await Task.sleep(for: .milliseconds(17))
            diagnostics.step(index, apply: applyStart.duration(to: inputStart), input: inputStart.duration(to: layoutStart),
                             layout: layoutStart.duration(to: settleStart), settle: settleStart.duration(to: .now))
            let focused = input.isFirstResponder
            diagnostics.observeFocus(focused, stage: "paced-\(index)")
            diagnostics.observeCaret(expectedLength: expected.utf16.count)
            retainedAll = retainedAll && input.text == expected && store.drafts[target] == expected
            XCTAssertTrue(focused, "Input focus must survive each streamed update")
            XCTAssertEqual(input.text, expected, "UIKit retains every delivered character")
            XCTAssertEqual(store.drafts[target], expected, "The binding retains every delivered character")
        }
        let retainedInput = find(window) === input
        XCTAssertTrue(retainedInput, "Streaming must retain the actual text input instance")
        var retainedIdentity = retainedInput
        for batch in 0..<10 {
            store.drafts[target] = ""
            try await Task.sleep(for: .milliseconds(20))
            for (index, character) in "Still here".enumerated() {
                store.apply(.upsert(target, .message(.init(id: "typing-stream", role: .assistant,
                    text: "Batch \(batch) chunk \(index)", isStreaming: true)), sequence: 1_000 + batch * 10 + index))
                input.insertText(String(character))
                window.layoutIfNeeded()
            }
            try await Task.sleep(for: .milliseconds(20))
            let focused = input.isFirstResponder
            diagnostics.observeFocus(focused, stage: "rapid-\(batch)")
            retainedAll = retainedAll && input.text == "Still here" && store.drafts[target] == "Still here"
            retainedIdentity = retainedIdentity && find(window) === input
            XCTAssertTrue(focused)
            XCTAssertTrue(find(window) === input)
            XCTAssertEqual(input.text, "Still here", "Rapid keyboard input must survive pending view updates")
            XCTAssertEqual(store.drafts[target], "Still here")
        }
        diagnostics.snapshot("before-explicit-resign")
        input.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.drafts[target], "Still here")
        retainedAll = retainedAll && store.drafts[target] == "Still here"
        print("COMPOSER_LOAD paced=\(text.utf16.count) rapidBatches=10 rapidCharacters=100 focusLosses=\(diagnostics.focusLosses) focusLossMetric=failedSamples retainedAll=\(retainedAll) retainedIdentity=\(retainedIdentity)")
    }

    /// Diagnose the keyboard handoff seen in #692 without changing the original streaming proof.
    /// Models the queued `insertText` calls observed in the failing hosted trace's keyboard gap.
    /// A deliberate focus cycle is setup here, not a focus rescue in the streaming test above.
    func testSelectionRecoveryAcrossNativeKeyboardHandoffAndQueuedInput() async throws {
        let store = CompanionStore(service: CompanionPreviewService(showsLongReply: true))
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        })
        window.makeKeyAndVisible()
        let diagnostics = FocusDiagnostics(window: window)
        defer {
            diagnostics.stop()
            window.isHidden = true; window.rootViewController = nil
            originalKeyWindow?.makeKey()
            store.shutdown()
        }
        try await Task.sleep(for: .milliseconds(400))
        func find(_ view: UIView) -> UITextView? { (view as? UITextView) ?? view.subviews.lazy.compactMap(find).first }
        let input = try XCTUnwrap(find(window))
        diagnostics.input = input
        diagnostics.traceNativeMutations(of: input)
        for queuedInput in [false, true] {
            store.drafts[target] = ""
            XCTAssertTrue(input.becomeFirstResponder())
            try await Task.sleep(for: .milliseconds(150))
            input.insertText("Stil")
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(input.selectedRange, NSRange(location: 4, length: 0))
            XCTAssertEqual(store.drafts[target], "Stil")
            diagnostics.stage = "handoff-\(queuedInput)-resign"
            XCTAssertTrue(input.resignFirstResponder())
            try await Task.sleep(for: .milliseconds(50))
            var expected = "Stil"
            for (index, character) in "l here\nStrea".enumerated() {
                diagnostics.stage = "handoff-\(queuedInput)-gap-\(index)"
                store.apply(.upsert(target, .message(.init(id: "handoff-stream", role: .assistant,
                    text: "Handoff chunk \(index)", isStreaming: true)), sequence: (queuedInput ? 3_000 : 2_000) + index))
                if queuedInput { input.insertText(String(character)); expected.append(character) }
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(17))
                XCTAssertEqual(input.text, expected)
                XCTAssertEqual(store.drafts[target], expected)
            }
            let beforeReturn = input.selectedRange
            diagnostics.stage = "handoff-\(queuedInput)-return"
            XCTAssertTrue(input.becomeFirstResponder())
            try await Task.sleep(for: .milliseconds(100))
            print("COMPOSER_HANDOFF queued=\(queuedInput) before=\(beforeReturn) after=\(input.selectedRange) expectedLength=\(expected.utf16.count)")
            XCTAssertEqual(input.selectedRange, beforeReturn, "Returning to the same editor must retain the latest native caret")
            for (index, character) in "ming characters 👩🏽‍💻 é".enumerated() {
                diagnostics.stage = "handoff-\(queuedInput)-typing-\(index)"
                input.insertText(String(character)); expected.append(character)
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(17))
                XCTAssertEqual(input.text, expected, "Every resumed character must append at the retained caret")
                XCTAssertEqual(store.drafts[target], expected)
                XCTAssertTrue(input.isFirstResponder)
                XCTAssertTrue(find(window) === input)
            }
        }
        input.resignFirstResponder()
    }

}
