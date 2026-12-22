import SwiftUI

struct CompanionHTMLFileView: View {
    @Environment(\.scenePhase) private var scenePhase
    let content: CompanionContent
    var origin: String? = nil
    @State private var showingInfo = false
    @State private var sourceMode = false
    @State private var reason: String?
    @State private var retry = 0
    @State private var ownerID = UUID()
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Picker("HTML view", selection: $sourceMode) { Text("Preview").tag(false); Text("Source").tag(true) }
                    .pickerStyle(.segmented).accessibilityIdentifier("companion-html-mode")
                Button { showingInfo = true } label: {
                    Image(systemName: "info.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("HTML preview information and actions")
                .accessibilityIdentifier("companion-html-info")
            }
            if sourceMode {
                CompanionSourceReader(source: content.text ?? "")
            } else if let reason {
                Text(reason).foregroundStyle(.secondary).accessibilityIdentifier("companion-html-unavailable")
                Button("Try isolated preview again") { self.reason = nil; retry += 1 }
                Button("Show Source") { sourceMode = true }
                Spacer(minLength: 0)
            } else {
                CompanionHTMLSandbox(source: content.text ?? "", stopped: { reason = $0 }, ownerID: ownerID).id(retry)
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .sheet(isPresented: $showingInfo) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("\(content.typeLabel) • \(content.sizeLabel)")
                            .accessibilityIdentifier("companion-content-metadata")
                        if let origin {
                            Text(origin).accessibilityIdentifier("companion-content-origin")
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Remote content is blocked. Inline scripts and styles run in the preview sandbox.")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("Remote loading is unavailable in this version. Open full view to load remote libraries, fonts, images or data outside the preview sandbox.")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("companion-html-remote-disabled")
                        }
                        if content.truncated { Text("Partial snapshot. Preview, Source and full view contain only the received text.").font(.caption).foregroundStyle(.secondary) }
                        Button(content.truncated ? "Copy partial source" : "Copy exact source", systemImage: "doc.on.doc") { UIPasteboard.general.string = content.text }
                            .accessibilityIdentifier("companion-html-copy")
                        CompanionHTMLFullViewButton(source: content.text ?? "", partial: content.truncated, willOpen: { sourceMode = true })
                    }.padding()
                }
                .navigationTitle("HTML preview")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingInfo = false }
                            .accessibilityIdentifier("companion-html-info-done")
                    }
                }
            }
            .presentationDetents([.large])
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { reason = "Page stopped while the app left the foreground. Source remains available." }
        }
    }
}
