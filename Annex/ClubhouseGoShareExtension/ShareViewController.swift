import SwiftUI
import notify
import UIKit
import UniformTypeIdentifiers
#if !SHARE_EXTENSION
import ClubhouseTransport
#endif

#if SHARE_EXTENSION
final class ShareViewController: UIViewController {
    private var preparation = SharePreparation()

    override func viewDidLoad() {
        super.viewDidLoad()
        preferredContentSize = CGSize(width: 440, height: 540)
        view.backgroundColor = .systemGroupedBackground
        showContent(VStack(spacing: 20) {
            ProgressView("Preparing share…")
            Button("Cancel") { [weak self] in self?.finish(cancel: true) }
        })
        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        preparation.loading = Task { [weak self, folder = preparation.folder] in
            do {
                try Task.checkCancellation()
                let store = try CompanionShareOutboxStore.sharedContainer()
                let draft = try await ShareIntake.read(items, in: folder)
                let directory = try await store.snapshot().directory
                try Task.checkCancellation()
                let rows = CGFloat(draft.files.count + (draft.text.isEmpty ? 0 : 1))
                self?.preferredContentSize.height = min(800, UIFontMetrics.default.scaledValue(for: 316 + rows * 76))
                self?.showContent(ShareComposerView(draft: draft, directory: directory, submit: { [weak self] target, note in
                    self?.isModalInPresentation = true
                    defer { self?.isModalInPresentation = false }
                    try await store.enqueue(draft, note: note, to: target)
                    try? FileManager.default.removeItem(at: folder)
                    self?.preferredContentSize.height = min(800, UIFontMetrics.default.scaledValue(for: 346))
                    notify_post(CompanionShareOutboxStore.notification)
                }, cancel: { [weak self] in self?.finish(cancel: true) }, done: { [weak self] in self?.finish(cancel: false) }))
            } catch {
                try? FileManager.default.removeItem(at: folder)
                guard !Task.isCancelled else { return }
                let issue = (error as? CompanionShareIssue) ?? .storage
                self?.showContent(VStack(spacing: 20) {
                    Text("Can’t share").font(.title2.bold())
                    Text(issue.localizedDescription).multilineTextAlignment(.center)
                    Button("Close") { [weak self] in self?.finish(cancel: true) }.buttonStyle(.borderedProminent)
                }.padding(24))
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        preparation.didDisappear(isBeingDismissed: isBeingDismissed || parent?.isBeingDismissed == true)
    }

    private func showContent<Content: View>(_ content: Content) {
        for child in children {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        let host = UIHostingController(rootView: content)
        addChild(host)
        host.view.backgroundColor = .clear
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    private func finish(cancel: Bool) {
        guard preparation.finish() else { return }
        if cancel {
            extensionContext?.cancelRequest(withError: CancellationError())
        } else {
            extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
#endif

#if SHARE_EXTENSION || DEBUG
/// The system may dismiss the extension without invoking either composer button. An interactive
/// dismissal only cleans up, since the host already owns completion in that case.
@MainActor struct SharePreparation {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var loading: Task<Void, Never>?
    private var finished = false

    mutating func didDisappear(isBeingDismissed: Bool) {
        if isBeingDismissed { _ = finish() }
    }

    mutating func finish() -> Bool {
        guard !finished else { return false }
        finished = true
        loading?.cancel()
        loading = nil
        try? FileManager.default.removeItem(at: folder)
        return true
    }
}

/// An NSItemProvider may advertise several encodings of one selection. Choose one, serially,
/// and consume each file inside its callback before the host removes the temporary URL.
nonisolated enum ShareIntake {
    static func read(_ items: [NSExtensionItem], in folder: URL) async throws -> CompanionShareDraft {
        guard items.count <= CompanionShareDraft.maximumCount,
              items.reduce(0, { $0 + ($1.attachments?.count ?? 0) }) <= CompanionShareDraft.maximumCount else {
            throw CompanionShareIssue.tooMany
        }
        try Task.checkCancellation()
        try CompanionShareOutboxStore.makeDirectory(folder)
        try Task.checkCancellation()
        var draft = CompanionShareDraft()
        var pieces = [String]()
        func append(_ text: String) throws {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !pieces.contains(value) else { return }
            guard value.utf8.count <= CompanionShareDraft.maximumTextBytes else { throw CompanionShareIssue.textTooLong }
            pieces.append(value)
        }
        for item in items {
            if let quote = item.attributedContentText {
                guard quote.length <= CompanionShareDraft.maximumTextBytes else { throw CompanionShareIssue.textTooLong }
                try append(quote.string)
            }
            for provider in item.attachments ?? [] {
                try Task.checkCancellation()
                let types = provider.registeredContentTypes
                let name = provider.suggestedName
                let isFile = types.contains(.fileURL)
                let includesURL = types.contains(.url)
                let representation = types.first { $0 != .fileURL && $0 != .url && $0.conforms(to: .data) }
                if (isFile && representation == nil) || (includesURL && !isFile) {
                    let value = try await url(provider, allowFile: isFile, folder: folder)
                    switch value {
                    case .file(let file): draft.files.append(file)
                    case .link(let link): try append(link)
                    }
                    continue
                }
                guard let representation else { throw CompanionShareIssue.invalidFile }
                let plain = types.first { $0.conforms(to: .plainText) }
                let rich = types.first { $0 == .rtf || $0 == .html }
                let namedFile = name.map { !($0 as NSString).pathExtension.isEmpty } == true
                if !isFile, !namedFile, representation.conforms(to: .text), let type = plain ?? rich ?? types.first(where: { $0 == .text }) {
                    let file = try await copy(provider, type: type, folder: folder, limit: CompanionShareDraft.maximumTextBytes)
                    try append(try snippet(file.source, type: type))
                } else {
                    draft.files.append(try await copy(provider, type: representation, folder: folder))
                }
            }
        }
        draft.text = pieces.joined(separator: "\n\n")
        _ = try draft.message(note: "")
        return draft
    }

    private enum Value: Sendable {
        case link(String)
        case file(CompanionShareDraft.File)
    }

    private static func url(_ provider: NSItemProvider, allowFile: Bool, folder: URL) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
                continuation.resume(with: Result {
                    guard let link = object as? URL else { throw CompanionShareIssue.invalidFile }
                    if link.isFileURL {
                        // A generic URL must not turn an arbitrary sandbox path into an attachment.
                        guard allowFile, link.startAccessingSecurityScopedResource() else { throw CompanionShareIssue.invalidFile }
                        defer { link.stopAccessingSecurityScopedResource() }
                        return .file(try stage(link, type: UTType(filenameExtension: link.pathExtension) ?? .data,
                                               name: link.lastPathComponent, folder: folder, limit: AnnexAttachmentFilename.maximumBytes))
                    }
                    guard ["https", "http"].contains(link.scheme?.lowercased() ?? ""), link.host != nil,
                          link.user == nil, link.password == nil else { throw CompanionShareIssue.privateLink }
                    return .link(link.absoluteString)
                })
            }
        }
    }

    private static func copy(_ provider: NSItemProvider, type: UTType, folder: URL,
                             limit: Int = AnnexAttachmentFilename.maximumBytes) async throws -> CompanionShareDraft.File {
        let name = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                continuation.resume(with: Result {
                    guard let url else { throw CompanionShareIssue.invalidFile }
                    return try stage(url, type: type, name: name, folder: folder, limit: limit)
                })
            }
        }
    }

    private static func stage(_ source: URL, type: UTType, name: String?, folder: URL, limit: Int) throws -> CompanionShareDraft.File {
        let url = folder.appendingPathComponent(UUID().uuidString)
        let count: Int
        do { count = try CompanionShareOutboxStore.copyFile(from: source, to: url, limit: limit) }
        catch CompanionShareIssue.tooLarge where limit == CompanionShareDraft.maximumTextBytes { throw CompanionShareIssue.textTooLong }
        var filename = name.flatMap { $0.isEmpty ? nil : $0 } ?? source.lastPathComponent
        if (filename as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension { filename += "." + ext }
        let typeHint = UTType(filenameExtension: (filename as NSString).pathExtension)
        let specific = type == .data || type == .image ? typeHint : type
        let mime = specific?.preferredMIMEType ?? typeHint?.preferredMIMEType ?? "application/octet-stream"
        return .init(attachment: try .init(filename: filename, mimeType: mime, bytes: count), source: url)
    }

    private static func snippet(_ url: URL, type: UTType) throws -> String {
        let data = try Data(contentsOf: url)
        if type == .rtf {
            return try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                          documentAttributes: nil).string
        }
        let encoding: String.Encoding = type.conforms(to: .utf16PlainText) ? .utf16 : .utf8
        guard let string = String(data: data, encoding: encoding) else { throw CompanionShareIssue.invalidFile }
        guard type == .html else { return string }
        // Never load a web view, scripts, stylesheets or remote images to recover a quotation.
        // A linear pass also bounds work on malformed snippets containing many unmatched "<"s.
        var text = "", tag = "", hidden: String?
        var inside = false
        for character in string {
            if character == "<" { inside = true; tag = "" }
            else if inside && character == ">" {
                inside = false
                let name = tag.prefix { !$0.isWhitespace }.lowercased()
                if let current = hidden {
                    if name == "/" + current { hidden = nil }
                } else if ["script", "style", "head"].contains(name) { hidden = name }
                else if ["br", "br/", "/p", "/div", "/li"].contains(name) { text.append("\n") }
            } else if inside { tag.append(character) }
            else if hidden == nil { text.append(character) }
        }
        return text
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
#endif
