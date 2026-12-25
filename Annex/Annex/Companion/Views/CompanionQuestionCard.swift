import SwiftUI
import ClubhouseTransport

struct CompanionQuestionCard: View {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    let question: CompanionQuestion
    var canRespond: Bool
    var actionsArePinned = false
    var respond: ([String: CompanionAnswer]) -> Void
    @State private var selections: [String: Set<String>] = [:]
    @State private var text: [String: String] = [:]
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let _ = performanceCounter?.redraw(.card)
        let controlsDisabled = question.resolution != .pending || !canRespond
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: "questionmark.bubble.fill").font(.headline).foregroundStyle(Color(palette.warning))
            if let message = question.desktopAnswerMessage {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("desktop-answer-\(question.id)")
            }
            ForEach(question.canAnswerOnPhone ? question.prompts : []) { prompt in
                VStack(alignment: .leading, spacing: 10) {
                    Text(CompanionTextLinks.onlyWebLinks(in: CompanionMarkdown.literal(prompt.text)))
                        .font(.subheadline.weight(.semibold))
                        .textSelection(.enabled)
                        .companionExactText(prompt.text)
                    ForEach(prompt.options) { option in
                        if actionsArePinned {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.label)
                                if let detail = option.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                            }
                        } else {
                        Button {
                            var selected = selections[prompt.id] ?? []
                            if prompt.allowsMultiple {
                                if selected.contains(option.id) { selected.remove(option.id) } else { selected.insert(option.id) }
                            } else { selected = [option.id] }
                            selections[prompt.id] = selected
                            text[prompt.id] = ""
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: selections[prompt.id]?.contains(option.id) == true ? "checkmark.circle.fill" : "circle")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(option.label)
                                    if let detail = option.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer(minLength: 0)
                            }.padding(12).background(Color(palette.tintSoft), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(controlsDisabled)
                        .accessibilityAddTraits(selections[prompt.id]?.contains(option.id) == true ? .isSelected : [])
                        }
                    }
                    if prompt.allowsFreeText && !actionsArePinned {
                        TextField("Your answer", text: Binding(get: { text[prompt.id] ?? "" }, set: { text[prompt.id] = $0; selections[prompt.id] = [] }), axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(2...6)
                            .disabled(controlsDisabled)
                            .accessibilityLabel("Answer: \(prompt.text)")
                    }
                }
            }
            if question.resolution == .pending {
                if actionsArePinned {
                    Label("Answer below", systemImage: "arrow.down").font(.subheadline).foregroundStyle(.secondary)
                } else {
                Button("Send answers", systemImage: "arrow.up") { respond(answers) }
                    .buttonStyle(.borderedProminent).companionProminentLabel()
                    .disabled(!canRespond || !CompanionStore.validAnswers(answers, for: question))
                    .accessibilityIdentifier("send-answers-\(question.id)")
                }
            } else if question.resolution == .submitting { ProgressView("Sending answers…") }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color(palette.warning).opacity(0.7), lineWidth: 1.5))
        .onChange(of: question.prompts) { _, _ in selections = [:]; text = [:] }
    }
    private var answers: [String: CompanionAnswer] {
        guard question.canAnswerOnPhone else { return [:] }
        return Dictionary(uniqueKeysWithValues: question.prompts.map { prompt in
            let freeText = text[prompt.id] ?? ""
            if !freeText.isEmpty { return (prompt.id, .text(freeText)) }
            let choices = prompt.options.filter { selections[prompt.id]?.contains($0.id) == true }.map(\.id)
            return (prompt.id, prompt.allowsMultiple ? .choices(choices) : .text(choices.first ?? ""))
        })
    }
    private var title: String {
        switch question.resolution {
        case .pending: "The agent has a question"
        case .submitting: "Sending your answer"
        case .answered: "Answered"
        case .cancelled: "Question withdrawn"
        case .uncertain: "Answer delivery unknown — refresh to check"
        }
    }
}

/// Read-only summary; each original request still has its existing full review and response gates.
struct CompanionDesktopQuestionsCard: View {
    let group: CompanionDesktopQuestions
    let hostName: String?
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(group.title, systemImage: "questionmark.bubble")
                .font(.headline).foregroundStyle(Color(palette.warning))
            Text(group.message(hostName: hostName)).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(Color(palette.warning).opacity(0.7), lineWidth: 1.5))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("companion-desktop-questions")
    }
}
