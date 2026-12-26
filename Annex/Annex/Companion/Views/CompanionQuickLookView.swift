import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct CompanionQuickLookController: UIViewControllerRepresentable {
    let file: CompanionFileExport

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.delegate = context.coordinator
        context.coordinator.load(file, into: controller)
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.load(file, into: controller)
    }

    static func dismantleUIViewController(_ controller: QLPreviewController, coordinator: Coordinator) {
        controller.dataSource = nil
        controller.delegate = nil
        coordinator.clear()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        private var loadedID: UUID?
        private var directory: URL?
        private var item: URL

        init(file: CompanionFileExport) {
            item = Self.temporaryURL(for: file)
        }

        private static func temporaryURL(for file: CompanionFileExport) -> URL {
            FileManager.default.temporaryDirectory
                .appending(component: "clubhouse-quicklook-" + UUID().uuidString, directoryHint: .isDirectory)
                .appending(component: file.filename, directoryHint: .notDirectory)
        }

        func load(_ file: CompanionFileExport, into controller: QLPreviewController) {
            guard loadedID != file.id else { return }
            controller.dataSource = nil
            clear()
            if loadedID != nil { item = Self.temporaryURL(for: file) }
            loadedID = file.id
            let folder = item.deletingLastPathComponent()
            do {
                // Never lose ownership of an earlier directory if its cleanup failed.
                guard directory == nil else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                directory = folder
                try file.bytes.write(to: item, options: [.atomic, .completeFileProtection])
                controller.contentUnavailableConfiguration = nil
                controller.dataSource = self
                controller.reloadData()
            } catch {
                clear()
                var errorView = UIContentUnavailableConfiguration.empty()
                errorView.text = "Quick Look unavailable"
                errorView.secondaryText = "Couldn't prepare a local copy. Try saving the file instead."
                controller.contentUnavailableConfiguration = errorView
            }
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            directory == nil ? 0 : 1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { item as NSURL }

        nonisolated func previewController(_ controller: QLPreviewController, shouldOpen url: URL, for item: QLPreviewItem) -> Bool {
            false
        }

        func clear() {
            if let directory {
                do {
                    try FileManager.default.removeItem(at: directory)
                    self.directory = nil
                } catch {
                    // Keep the URL for a second cleanup attempt on release.
                }
            }
        }

        nonisolated deinit {
            Task { @MainActor [directory] in
                if let directory { try? FileManager.default.removeItem(at: directory) }
            }
        }
    }
}

struct CompanionFileExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { CompanionFileExport.supportedContentTypes }
    static var writableContentTypes: [UTType] { CompanionFileExport.supportedContentTypes }
    let bytes: Data
    let saveContentType: UTType

    init(file: CompanionFileExport) {
        bytes = file.bytes
        saveContentType = file.saveContentType
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else {
            throw CompanionContentError.unavailable("This file's bytes aren't available.")
        }
        self.bytes = bytes
        saveContentType = CompanionFileExport.saveContentType(for: configuration.contentType)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try fileWrapper(for: configuration.contentType)
    }

    func fileWrapper(for requestedType: UTType) throws -> FileWrapper {
        guard requestedType == saveContentType, Self.writableContentTypes.contains(requestedType) else {
            throw CompanionContentError.unavailable("Save this file in its original format.")
        }
        return FileWrapper(regularFileWithContents: bytes)
    }
}

struct CompanionFileShareView: UIViewControllerRepresentable {
    let file: CompanionFileExport
    let completed: @MainActor (String?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let provider = NSItemProvider()
        provider.suggestedName = file.filename
        provider.registerDataRepresentation(forTypeIdentifier: file.contentType.identifier, visibility: .all) { [file] completion in
            completion(file.bytes, nil)
            return nil
        }
        let configuration = UIActivityItemsConfiguration(itemProviders: [provider])
        let controller = UIActivityViewController(activityItemsConfiguration: configuration)
        controller.completionWithItemsHandler = { [completed] _, _, _, error in
            let message = CompanionFileExport.failureMessage(error)
            Task { @MainActor in completed(message) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: ()) {
        controller.completionWithItemsHandler = nil
        controller.activityItemsConfiguration = nil
    }
}

struct CompanionFileExportBar: View {
    let content: CompanionContent
    @State private var sharing: CompanionFileExport?
    @State private var saving: CompanionFileExport?
    @State private var showingExporter = false
    @State private var exportError: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { actions }.fixedSize()
            VStack { actions }
        }
        .buttonStyle(.bordered)
        .fileExporter(isPresented: $showingExporter, document: saving.map(CompanionFileExportDocument.init(file:)),
                      contentType: saving?.saveContentType ?? .data, defaultFilename: saving?.filename) { result in
            if case .failure(let error) = result {
                exportError = CompanionFileExport.failureMessage(error)
            }
        }
        .onChange(of: showingExporter) { _, presented in if !presented { saving = nil } }
        .sheet(item: $sharing) { file in
            CompanionFileShareView(file: file) { error in
                sharing = nil
                exportError = error
            }
            .companionSheetChrome(kind: .system, size: .compact)
        }
        .alert("Couldn't export this file", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    @ViewBuilder private var actions: some View {
        Button {
            prepare { sharing = $0 }
        } label: {
            Label("Share", systemImage: "square.and.arrow.up").frame(minWidth: 44, minHeight: 44)
        }
        Button {
            prepare { saving = $0; showingExporter = true }
        } label: {
            Label("Save to Files", systemImage: "folder.badge.plus").frame(minWidth: 44, minHeight: 44)
        }
    }

    private func prepare(_ present: (CompanionFileExport) -> Void) {
        do { present(try CompanionFileExport(content: content)) }
        catch { exportError = error.localizedDescription }
    }
}

struct CompanionFallbackFileView: View {
    let content: CompanionContent
    @State private var preview: CompanionFileExport?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "doc").font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(content.name).font(.headline).textSelection(.enabled)
                Text(content.typeLabel).font(.caption.bold())
                    .padding(.vertical, 5).padding(.horizontal, 10)
                    .background(.quaternary, in: Capsule())
                Text(content.sizeLabel).font(.subheadline).foregroundStyle(.secondary)
                if let file = try? CompanionFileExport(content: content) {
                    Text("Quick Look can open a local copy if it supports this format.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button {
                        preview = file
                    } label: {
                        Label("Quick Look", systemImage: "eye").frame(minWidth: 44, minHeight: 44)
                    }.buttonStyle(.borderedProminent)
                    CompanionFileExportBar(content: content)
                } else {
                    Text("Only file details are available. Open the file on your computer.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical)
        }
        .sheet(item: $preview) { file in
            NavigationStack {
                CompanionQuickLookController(file: file)
                    .navigationTitle(file.filename)
                    .navigationBarTitleDisplayMode(.inline)
                    .companionSheetChrome(kind: .readOnly)
            }
        }
    }
}
