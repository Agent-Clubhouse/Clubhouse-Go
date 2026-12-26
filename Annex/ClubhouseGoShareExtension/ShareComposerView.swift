import SwiftUI
import UniformTypeIdentifiers

/// Shared by the extension and the DEBUG simulator fixture. The only positive acknowledgement
/// follows a durable enqueue. The extension has neither credentials nor a live desktop connection.
struct ShareComposerView: View {
    let draft: CompanionShareDraft
    let directory: CompanionShareDirectory
    let submit: (CompanionShareTarget, String) async throws -> Void
    let cancel: () -> Void
    let done: () -> Void
    @State private var selected: CompanionShareTarget.Route?
    @State private var note = ""
    @State private var saving = false
    @State private var problem: String?
    @State private var queued: Bool
    @FocusState private var writing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    init(draft: CompanionShareDraft, directory: CompanionShareDirectory, queued: Bool = false,
         submit: @escaping (CompanionShareTarget, String) async throws -> Void,
         cancel: @escaping () -> Void, done: @escaping () -> Void) {
        self.draft = draft
        self.directory = directory
        self.submit = submit
        self.cancel = cancel
        self.done = done
        _selected = State(initialValue: directory.selection?.id)
        _queued = State(initialValue: queued)
    }

    private var target: CompanionShareTarget? { directory.targets.first { $0.id == selected } }
    private var accent: Color { Color(red: 0.04, green: 0.40, blue: 0.38) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if queued {
                    confirmation
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Send to Dispatcher").font(.title2.bold())
                        Spacer(minLength: 8)
                        Button("Cancel", action: cancel).disabled(saving).frame(minHeight: 44)
                    }
                    if let target {
                        picker(target)
                    } else {
                        Label("Open Clubhouse Go and connect to a computer with Dispatcher turned on.", systemImage: "desktopcomputer")
                            .font(.subheadline)
                    }
                    VStack(spacing: 8) {
                        if !draft.text.isEmpty { textChip }
                        ForEach(draft.files) { file in
                            let attachment = file.attachment
                            let type = UTType(mimeType: attachment.mimeType)?.localizedDescription ?? "File"
                            let size = ByteCountFormatter.string(fromByteCount: Int64(attachment.bytes), countStyle: .file)
                            chip(attachment.filename, subtitle: "\(type) · \(size)",
                                 icon: attachment.mimeType.hasPrefix("image/") ? "photo" : "doc.text")
                        }
                    }
                    TextField("Optional note", text: $note,
                              prompt: Text("Add a note (optional)").foregroundColor(.primary.opacity(0.68)), axis: .vertical)
                        .lineLimit(2...6).focused($writing)
                        .padding(14).background(.background, in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityLabel("Optional note")
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                    Button(action: save) {
                        if saving {
                            ProgressView().tint(.white).frame(maxWidth: .infinity)
                        } else {
                            Label(target?.online == true ? "Send" : "Queue",
                                  systemImage: target?.online == true ? "paperplane.fill" : "tray.and.arrow.down.fill")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(target == nil || saving)
                    .accessibilityIdentifier("share.submit")
                    .buttonStyle(.borderedProminent).tint(accent).controlSize(.large)
                    .font(.headline)
                }
            }
            .frame(maxWidth: 540).padding(20).frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor: .systemGroupedBackground))
        .interactiveDismissDisabled(saving)
    }

    private func picker(_ current: CompanionShareTarget) -> some View {
        Menu {
            Picker("Dispatcher", selection: $selected) {
                ForEach(directory.targets) { choice in
                    Text("\(choice.dispatcher) · \(choice.computer) · \(choice.online ? "Online" : "Offline")")
                        .tag(Optional(choice.id))
                }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.title3).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 4) {
                    Text(current.dispatcher).font(.headline)
                    Text("\(current.computer) · \(current.online ? "Online" : "Offline")")
                        .font(.subheadline).foregroundStyle(Color.primary.opacity(0.72))
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.subheadline.weight(.semibold))
            }
            .padding(14).background(.background, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain).accessibilityIdentifier("share.dispatcher")
        .accessibilityHint("Choose a paired computer")
        .disabled(saving)
    }

    private var textChip: some View {
        let link = URL(string: draft.text)
        let web = ["http", "https"].contains(link?.scheme?.lowercased() ?? "") && link?.host != nil
        return chip(draft.text, subtitle: web ? "Web link" : "Shared text", icon: web ? "link" : "text.quote")
    }

    private func chip(_ title: String, subtitle: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.body.weight(.medium)).frame(width: 32, height: 32)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.medium)).lineLimit(typeSize.isAccessibilitySize ? 5 : 2)
                    .truncationMode(.middle)
                Text(subtitle).font(.footnote).foregroundStyle(Color.primary.opacity(0.72))
            }
            Spacer(minLength: 0)
        }
        .padding(12).background(.background, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }

    private var confirmation: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.teal)
                .accessibilityHidden(true)
            Text("Queued locally — will send when connected").font(.title2.bold()).multilineTextAlignment(.center)
            if let target {
                Text("\(target.dispatcher) · \(target.computer)").font(.headline)
            }
            Text("Open Clubhouse Go to connect or manage pending shares.")
                .foregroundStyle(Color.primary.opacity(0.72)).multilineTextAlignment(.center)
            Button("Done", action: done).buttonStyle(.borderedProminent).controlSize(.large).tint(accent)
                .accessibilityIdentifier("share.done")
        }
        .frame(maxWidth: .infinity).padding(.vertical, 28)
    }

    private func save() {
        guard let target, !saving, !queued else { return }
        saving = true
        writing = false
        problem = nil
        Task {
            defer { saving = false }
            do {
                try await submit(target, note)
                queued = true
            } catch {
                problem = ((error as? CompanionShareIssue) ?? .storage).localizedDescription
            }
        }
    }
}
