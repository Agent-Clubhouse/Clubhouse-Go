import SwiftUI

struct CompanionHTMLFileView: View {
    @Environment(\.scenePhase) private var scenePhase
    let content: CompanionContent
    let identity: CompanionHTMLIdentity?
    @State private var sourceMode = false
    @State private var perViewRemote = false
    @State private var blockedForView = false
    @State private var reason: String?
    @State private var retry = 0
    @State private var ownerID = UUID()
    @State private var consent = CompanionHTMLConsentStore.shared
    private var remote: Bool { CompanionHTMLPreviewPolicy.remoteContentEnabled && !blockedForView && (perViewRemote || identity.map(consent.permits) == true) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("HTML view", selection: $sourceMode) { Text("Preview").tag(false); Text("Source").tag(true) }
                .pickerStyle(.segmented).accessibilityIdentifier("companion-html-mode")
            if sourceMode {
                CompanionSourceReader(source: content.text ?? "")
            } else if let reason {
                Text(reason).foregroundStyle(.secondary).accessibilityIdentifier("companion-html-unavailable")
                Button("Try isolated preview again") { self.reason = nil; retry += 1 }
                Button("Show Source") { sourceMode = true }
                Spacer(minLength: 0)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(remote ? "Remote content is allowed. Page data may be sent to remote servers. Navigation, downloads and app access remain blocked." : "Remote content is blocked. Inline scripts and styles run in the preview sandbox.")
                        .font(.caption).foregroundStyle(.secondary)
                    if CompanionHTMLPreviewPolicy.remoteContentEnabled, let identity, consent.permits(identity) {
                        Text("Remembered permission: \(identity.fileID.map { String($0.prefix(12)) } ?? String(identity.projectID.prefix(12))) • revocable in Settings")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if CompanionHTMLPreviewPolicy.remoteContentEnabled {
                        HStack {
                            Button(remote ? "Block remote content for this view" : "Load remote content") {
                                if remote { perViewRemote = false; blockedForView = true }
                                else { blockedForView = false; perViewRemote = true }
                            }.accessibilityIdentifier("companion-html-remote")
                            if let identity {
                                Menu("Remember…") {
                                    if identity.fileID != nil { Button("Remember for this file") { consent.remember(identity, scope: .file); perViewRemote = false; blockedForView = false } }
                                    Button("Remember for this project") { consent.remember(identity, scope: .project); perViewRemote = false; blockedForView = false }
                                }.accessibilityIdentifier("companion-html-remember")
                            }
                        }
                    } else {
                        Text("Remote loading is unavailable in this version. Open full view to load remote libraries, fonts, images or data outside the preview sandbox.")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("companion-html-remote-disabled")
                    }
                }
                CompanionHTMLSandbox(source: content.text ?? "", remote: remote, stopped: { reason = $0 }, ownerID: ownerID).id("\(retry):\(remote)")
                    .frame(maxHeight: .infinity)
            }
            if content.truncated { Text("Partial snapshot. Preview, Source and full view contain only the received text.").font(.caption).foregroundStyle(.secondary) }
            Button(content.truncated ? "Copy partial source" : "Copy exact source", systemImage: "doc.on.doc") { UIPasteboard.general.string = content.text }
                .accessibilityIdentifier("companion-html-copy")
            CompanionHTMLFullViewButton(source: content.text ?? "", partial: content.truncated, willOpen: { CompanionHTMLPresentationDiagnosis.event("file will switch to Source owner=\(ownerID)"); sourceMode = true })
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: identity.map(consent.permits) ?? false) { _, allowed in
            if !allowed { perViewRemote = false }
        }
        .onChange(of: sourceMode) { _, mode in CompanionHTMLPresentationDiagnosis.event("file sourceMode=\(mode) owner=\(ownerID)"); if mode { perViewRemote = false } }
        .onAppear { CompanionHTMLPresentationDiagnosis.event("file onAppear owner=\(ownerID) source=\(sourceMode)") }
        .onDisappear { CompanionHTMLPresentationDiagnosis.event("file onDisappear owner=\(ownerID) source=\(sourceMode)") }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { perViewRemote = false; reason = "Page stopped while the app left the foreground. Source remains available." }
        }
    }
}

struct CompanionHTMLPermissionSettings: View {
    @State private var consent = CompanionHTMLConsentStore.shared
    var body: some View {
        List {
            Section {
                if consent.grants.isEmpty { Text("No remembered HTML remote-content permissions") }
                ForEach(consent.grants) { grant in
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(grant.scope == .file ? "File" : "Project") permission \(grant.identifier.prefix(12))").font(.headline)
                        Button("Forget", role: .destructive) { consent.forget(grant) }
                            .accessibilityLabel("Forget \(grant.scope.rawValue) permission \(grant.identifier.prefix(12))")
                    }
                }
            } footer: {
                Text("Forgetting a permission blocks remote content in affected live previews. Only opaque file/project identifiers and the choice are stored; private paths and page content are not saved here.")
            }
        }.navigationTitle("HTML remote permissions").navigationBarTitleDisplayMode(.inline)
    }
}
