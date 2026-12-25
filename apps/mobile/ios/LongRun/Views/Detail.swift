import SwiftUI

struct Detail: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let key: SessionKey
    let now: Date
    let composing: FocusState<String?>.Binding

    var body: some View {
        ScrollViewReader { proxy in
            content.screenScroll(bottomInset: composing.wrappedValue == nil ? 98 : 18)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    guard let active = composing.wrappedValue else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                        proxy.scrollTo("answer." + active, anchor: UnitPoint(x: 0.5, y: 0.24))
                    }
                }
        }.scrollIndicators(.hidden)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let device = store.device(key.deviceId),
                let instance = device.snapshot?.instances.first(where: { $0.id == key.codexInstanceId }),
                let session = device.snapshot?.session(key)
            {
                BackLine(name: instance.displayName)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 13) {
                        Text(session.title).font(.title2.bold()).tracking(-0.4).fixedSize(
                            horizontal: false, vertical: true)
                        HStack(spacing: 9) {
                            StatusDot(color: session.state.color, size: 8, halo: true)
                            Text(session.state.title).font(.footnote.weight(.semibold)).foregroundStyle(
                                session.state.color)
                        }.padding(.leading, 4)
                    }
                    Spacer(minLength: 0)
                    QuotaRing(value: session.quota, large: true, live: device.ready(at: now))
                }
                .padding(.horizontal, 2)
                DeviceStatus(device: device, now: now)
                if let goalStatus = session.goalStatus {
                    LabeledContent("目标状态", value: goalStatus).font(.subheadline)
                        .foregroundStyle(Color.muted).padding(.horizontal, 4)
                }
                if let result = session.result, !result.text.isEmpty {
                    DisclosureGroup("本轮结果") {
                        Text(result.text).font(.subheadline).lineSpacing(4).padding(.top, 10)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                    .font(.subheadline.weight(.medium)).padding(16).glassCard()
                }
                let last = device.record.operations.last { $0.key == key }
                if let operation = last, device.ready(at: now) || operation.state == .unknown {
                    ReceiptLine(state: operation.state)
                }
                if last?.state.inFlight != true {
                    ForEach(session.prompts) { prompt in
                        if let ticket = device.ticket(for: key, prompt: prompt),
                            last?.matches(prompt) != true
                        {
                            let draft = device.record.drafts?.first { $0.matches(key, prompt) }
                            DecisionCard(
                                ticket: ticket, reason: device.blocked(ticket, now: now), draft: draft,
                                composing: composing
                            )
                            .id(ticket.editorID)
                        }
                    }
                }
            } else {
                BackLine(name: "返回")
                EmptyNote(icon: "arrow.clockwise", title: "此会话已不在当前授权范围内")
            }
        }
    }
}

private struct ReceiptLine: View {
    let state: ReceiptState
    var body: some View {
        let color: Color = state == .observed ? .positive : state.inFlight ? .actionBlue : .caution
        HStack(spacing: 10) {
            if state.inFlight {
                ProgressView().tint(color).frame(width: 22)
            } else {
                Image(systemName: state == .observed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.title3)
            }
            Text(state.title).font(.subheadline.weight(.semibold))
            Spacer(minLength: 0)
        }
        .foregroundStyle(color).padding(16).glassCard(tint: color)
        .accessibilityElement(children: .combine).accessibilityIdentifier("receipt." + state.rawValue)
    }
}

private struct DecisionCard: View {
    @Environment(MobileStore.self) private var store
    let ticket: Ticket
    let reason: ClientError?
    let composing: FocusState<String?>.Binding
    @State private var input: AnswerInput
    @State private var busy = false
    @State private var error: String?
    @State private var confirmControl = false

    init(ticket: Ticket, reason: ClientError?, draft: TextDraft?, composing: FocusState<String?>.Binding) {
        self.composing = composing
        self.ticket = ticket
        self.reason = reason
        _input = State(
            initialValue: AnswerInput(
                action: ticket.prompt.kind == .approval ? nil : ticket.prompt.actions.first,
                answers: draft?.fields ?? [:], message: draft?.message ?? ""))
    }

    private var prompt: Prompt { ticket.prompt }
    private var valid: Bool { reason == nil && !busy && (try? prompt.normalized(input)) != nil }

    var body: some View {
        if prompt.kind == .pause || prompt.kind == .resume {
            if reason == nil, let action = prompt.actions.first {
                Button(action.title) { confirmControl = true }
                    .buttonStyle(ActionButton(secondary: true)).disabled(busy)
                    .accessibilityIdentifier("control." + action.rawValue)
                    .confirmationDialog(action.title + "？", isPresented: $confirmControl, titleVisibility: .visible) {
                        Button(action == .pause ? "确认暂停" : "确认继续") { send() }
                    }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(Color.danger) }
        } else if prompt.kind != .followUp || reason == nil {
            VStack(alignment: .leading, spacing: 14) {
                Text(prompt.text).font(.body.weight(.semibold)).lineSpacing(3)
                if prompt.kind == .question {
                    ForEach(prompt.questions) { question in
                        if prompt.questions.count > 1 || question.text != prompt.text {
                            Text(question.text).font(.subheadline.weight(.medium))
                        }
                        if question.options.isEmpty {
                            inputField(
                                "输入回答", field: question.id,
                                value: Binding(
                                    get: { input.answers[question.id] ?? "" },
                                    set: { input.answers[question.id] = $0 }))
                        } else {
                            VStack(spacing: 8) {
                                ForEach(question.options, id: \.self) { option in
                                    choice(option, description: question.description(of: option), selected: input.answers[question.id] == option) {
                                        input.answers[question.id] = option
                                    }.accessibilityIdentifier("choice." + option)
                                }
                                if question.allowsOther == true {
                                    inputField("其他回答", field: question.id, value: Binding(
                                        get: {
                                            let value = input.answers[question.id] ?? ""
                                            return question.options.contains(value) ? "" : value
                                        },
                                        set: { input.answers[question.id] = $0 }))
                                }
                            }
                        }
                    }
                } else if prompt.kind == .approval {
                    VStack(spacing: 8) {
                        ForEach(prompt.actions) { action in
                            choice(action.title, selected: input.action == action) { input.action = action }
                                .accessibilityIdentifier("approval." + action.rawValue)
                        }
                    }
                } else {
                    inputField("输入下一步要求", field: "followup", value: $input.message)
                }
                if input.message.utf8.count > Prompt.maxAnswerBytes
                    || input.answers.values.contains(where: { $0.utf8.count > Prompt.maxAnswerBytes })
                {
                    Text("内容过长，请缩短后再提交").font(.footnote).foregroundStyle(Color.caution)
                }
                if let reason {
                    if reason != .offline {
                        Text(reason.localizedDescription).font(.footnote).foregroundStyle(Color.caution)
                    }
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                        Text("有效至")
                        Text(prompt.expiresAt, format: .dateTime.hour().minute())
                    }.font(.caption).foregroundStyle(Color.muted)
                    Button(prompt.kind == .followUp ? "发送追问" : "提交决定") { send() }
                        .buttonStyle(ActionButton()).disabled(!valid).accessibilityIdentifier("submit")
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Color.danger) }
            }
            .disabled(reason != nil || busy)
            .onDisappear { composing.wrappedValue = nil }
            .onChange(of: input) { old, new in
                guard
                    old.message != new.message
                        || prompt.questions.contains(where: {
                            $0.acceptsText && old.answers[$0.id] != new.answers[$0.id]
                        })
                else { return }
                store.storeText(new, ticket: ticket)
            }
            .padding(16).glassCard(tint: prompt.kind == .followUp ? .actionBlue : .caution)
        }
    }

    private func inputField(_ title: String, field: String, value: Binding<String>) -> some View {
        TextField(title, text: value, axis: .vertical).lineLimit(2...6).font(.subheadline)
            .padding(12).background(Color.tile, in: RoundedRectangle(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(Color.line) }
            .focused(composing, equals: field)
            .accessibilityIdentifier("answer")
            .id("answer." + field)
    }

    private func choice(_ title: String, description: String? = nil, selected: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "circle.inset.filled" : "circle")
                    .foregroundStyle(selected ? Color.ink : Color.quiet).font(.body)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline)
                    if let description { Text(description).font(.caption).foregroundStyle(Color.muted) }
                }.multilineTextAlignment(.leading).padding(.vertical, 10)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).frame(minHeight: 47)
            .background(selected ? Color.wash : Color.tile, in: RoundedRectangle(cornerRadius: 13))
            .overlay {
                RoundedRectangle(cornerRadius: 13).strokeBorder(selected ? Color.brand : Color.ink.opacity(0.18))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(Press()).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func send() {
        guard valid else { return }
        composing.wrappedValue = nil
        busy = true
        error = nil
        Task {
            do { try await store.submit(ticket, input: input) } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}
