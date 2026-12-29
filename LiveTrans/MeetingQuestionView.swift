import SwiftUI

struct MeetingQuestionView: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var questionFocused: Bool
    @State private var question = ""
    @State private var approval: Request?
    @State private var running: RunningRequest?
    @State private var result: Result?

    let model: SessionModel
    let openParagraph: (UUID) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if model.sessionID != nil {
                    Form {
                        Section {
                            TextField("현재 회의에 질문하세요", text: $question, axis: .vertical)
                                .lineLimit(2...5)
                                .focused($questionFocused)
                                .disabled(running != nil)
                            if running != nil {
                                ProgressView("답변을 만드는 중…")
                                Button("요청 취소", role: .cancel) {
                                    stopRequest()
                                    result = .message("요청을 취소했습니다.")
                                }
                            } else {
                                Button("질문하기", action: prepareQuestion)
                                    .buttonStyle(.borderedProminent)
                                    .tint(Palette.primary)
                                    .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        } header: {
                            editorialSectionHeader("질문")
                        }
                        if running == nil {
                            Section {
                                answerContent
                            } header: {
                                editorialSectionHeader("답변")
                            }
                        }
                    }
                    .formStyle(.grouped)
                    .editorialSheetChrome()
                } else {
                    ContentUnavailableView("열려 있는 회의가 없습니다", systemImage: "text.page")
                }
            }
            .navigationTitle("현재 회의에 질문")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") {
                        stopRequest()
                        dismiss()
                    }
                }
            }
        }
        .sheet(item: $approval) { request in
            SendConfirmation(request: request) {
                guard approval?.id == request.id else { return }
                approval = nil
                beginRequest(request)
            }
        }
        .onChange(of: question) { result = nil }
        .onChange(of: model.blocks) {
            guard case .answer(_, let input) = result, !scopeIsCurrent(input) else { return }
            result = .message(Self.staleEvidence)
        }
        .onChange(of: model.sessionID) {
            stopRequest()
            approval = nil
            question = ""
            result = nil
        }
        .onDisappear {
            stopRequest()
            approval = nil
        }
        #if os(macOS)
        .frame(width: 600, height: 540)
        #endif
    }

    @ViewBuilder
    private var answerContent: some View {
        switch result {
        case .message(let text):
            Text(text).foregroundStyle(Palette.mutedForeground)
        case .answer(let answer, let input):
            Text(verbatim: answer.text)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(answer.citations) { citation in
                Button {
                    guard scopeIsCurrent(input) else {
                        result = .message(Self.staleEvidence)
                        return
                    }
                    openParagraph(citation.blockID)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("문단 \(citation.number)", systemImage: "arrow.up.right")
                            .editorialTag(foreground: Palette.primary)
                        Text(verbatim: citation.quote)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(EditorialPressButtonStyle())
                .accessibilityHint("본창에서 이 문단의 원문과 번역 열기")
            }
        case nil:
            Text(model.blocks.isEmpty
                 ? "현재 회의에 확정된 문단이 없습니다."
                 : "현재 회의에서 질문과 관련된 문단만 근거로 사용합니다.")
                .foregroundStyle(Palette.mutedForeground)
        }
    }

    private func prepareQuestion() {
        guard running == nil, approval == nil, let snapshot = model.snapshot() else { return }
        questionFocused = false
        guard let input = MeetingQuestion.prepare(question, snapshot: snapshot) else {
            result = .message(Self.noEvidence)
            return
        }
        result = nil
        let request = Request(input: input, settings: RefineSettings.current(.meeting))
        if request.settings.provider == .onDevice {
            beginRequest(request)
        } else {
            approval = request
        }
    }

    private func beginRequest(_ request: Request) {
        guard running == nil, model.sessionID == request.input.sessionID else { return }
        running = RunningRequest(id: request.id, task: Task { await respond(to: request) })
    }

    private func respond(to request: Request) async {
        defer {
            if running?.id == request.id { running = nil }
        }
        guard isCurrent(request) else { return }
        let input = request.input
        if request.settings.provider != .onDevice, !scopeIsCurrent(input) {
            result = .message("전송하기 전에 근거 문단이 바뀌었습니다. 다시 질문하고 전송할 내용을 확인해 주세요.")
            return
        }
        do {
            let answer = try await MeetingQuestion.respond(to: input, settings: request.settings)
            guard isCurrent(request) else { return }
            guard scopeIsCurrent(input) else {
                result = .message(Self.staleEvidence)
                return
            }
            result = answer.map { .answer($0, input) } ?? .message(Self.noEvidence)
        } catch is CancellationError {
            return
        } catch let error as MeetingQuestion.QuestionError {
            guard isCurrent(request) else { return }
            result = .message(error.localizedDescription)
        } catch {
            guard isCurrent(request) else { return }
            result = .message("설정한 모델에서 답변을 받지 못했습니다. 사용 가능 여부와 회의 모델 설정을 확인해 주세요.")
        }
    }

    private func scopeIsCurrent(_ input: MeetingQuestion.Input) -> Bool {
        guard let snapshot = model.snapshot() else { return false }
        return MeetingQuestion.scopeIsCurrent(input, snapshot: snapshot)
    }

    private func isCurrent(_ request: Request) -> Bool {
        !Task.isCancelled && running?.id == request.id && model.sessionID == request.input.sessionID
    }

    private func stopRequest() {
        running?.task.cancel()
        running = nil
    }

    private static let noEvidence = "현재 회의에서 질문에 답할 근거를 찾지 못했습니다."
    private static let staleEvidence = "근거 문단이 바뀌어 답변을 표시할 수 없습니다. 다시 질문해 주세요."

    private enum Result {
        case message(String)
        case answer(MeetingQuestion.Answer, MeetingQuestion.Input)
    }

    private struct Request: Identifiable {
        let id = UUID()
        let input: MeetingQuestion.Input
        let settings: RefineSettings
    }

    private struct RunningRequest {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct SendConfirmation: View {
        @Environment(\.dismiss) private var dismiss
        let request: Request
        let send: () -> Void

        var body: some View {
            let settings = request.settings
            let server: String? = switch settings.provider {
            case .openAI: "api.openai.com"
            case .claude: "api.anthropic.com"
            case .local: localServerURL(settings.baseURL)?.absoluteString
            case .onDevice: nil
            }
            let hasModel = !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            NavigationStack {
                Form {
                    Section {
                        LabeledContent("제공자", value: settings.provider.label)
                        LabeledContent("모델", value: hasModel ? settings.model : "회의 모델 설정에서 모델을 선택하세요")
                        LabeledContent("서버 주소", value: server ?? "회의 모델 설정에서 올바른 주소를 입력하세요")
                    } header: {
                        editorialSectionHeader("전송 대상")
                    }
                    Section {
                        Text(verbatim: request.input.question)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("이번 요청에서 이 질문과 아래 문단의 원문·최신 번역만 전송합니다. 회의 메모, 다른 회의, 오디오, 요약·회의록 편집본이나 제안은 보내지 않습니다.")
                            .font(.callout)
                            .foregroundStyle(Palette.mutedForeground)
                    } header: {
                        editorialSectionHeader("전송할 질문")
                    }
                    ForEach(request.input.passages) { passage in
                        Section {
                            passageText("원문", text: passage.source)
                            if let translation = passage.translation {
                                passageText("최신 번역", text: translation)
                            }
                        } header: {
                            editorialSectionHeader("문단 \(passage.number) · \(passage.id)")
                        }
                    }
                }
                .formStyle(.grouped)
                .editorialSheetChrome()
                .navigationTitle("질문 전송 확인")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("취소", role: .cancel) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("전송 및 답변 받기", action: send)
                            .tint(Palette.primary)
                            .disabled(server == nil || !hasModel)
                    }
                }
            }
            #if os(macOS)
            .frame(width: 520, height: 520)
            #endif
        }

        private func passageText(_ label: String, text: String) -> some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.caption).foregroundStyle(Palette.mutedForeground)
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
