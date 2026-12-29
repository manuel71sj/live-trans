import SwiftUI

struct MeetingHistoryQuestionView: View {
    @FocusState private var questionFocused: Bool
    @State private var archive = Archive.loading
    @State private var archiveReload = 0
    @State private var selectedIDs: Set<UUID> = []
    @State private var question = ""
    @State private var approval: Approval?
    @State private var running: Running?
    @State private var result: Result?
    @State private var destination: HistoryQuestion.Reference?

    private enum Archive {
        case loading, ready([MeetingHistoryEntry]), unavailable
    }

    private enum Result {
        case message(String)
        case answer(HistoryQuestion.Request, HistoryQuestion.Answer)
    }

    private struct Approval {
        let request: HistoryQuestion.Request
        let settings: RefineSettings
        let receiver: String
    }

    private struct Running {
        let id: UUID
        var label: String
        let task: Task<Void, Never>
    }

    private static let noEvidence = "선택한 회의에서 질문에 답할 근거를 찾지 못했습니다."
    private static let staleEvidence = "선택한 회의 기록이 바뀌었습니다. 다시 질문해 주세요."
    private static let unavailable = "설정한 회의 모델을 사용할 수 없습니다. 모델 설정과 연결을 확인해 주세요."

    var body: some View {
        Group {
            if let approval {
                confirmation(approval)
            } else {
                questionForm
            }
        }
        .navigationTitle(approval == nil ? "저장된 회의에 질문" : "질문 전송 확인")
        .navigationDestination(isPresented: citationPresented) {
            if let destination {
                ArchivedMeetingView(entry: destination.entry, paragraphDestination: .init(
                    id: destination.passage.blockID,
                    field: destination.passage.translation == nil ? .source : .translation
                ), expectedEvidence: destination)
            }
        }
        .task(id: archiveReload) { await loadArchive() }
        .onDisappear {
            stopWork()
            approval = nil
        }
    }

    private var questionForm: some View {
        Form {
            Section {
                TextField("선택한 회의에 질문하세요", text: Binding {
                    question
                } set: { value in
                    guard question != value else { return }
                    question = value
                    clearRequest()
                }, axis: .vertical)
                .lineLimit(2...4)
                .focused($questionFocused)
                if let running {
                    ProgressView(running.label)
                    Button("취소", role: .cancel) {
                        stopWork()
                        result = .message("요청을 취소했습니다.")
                    }
                } else {
                    Button("질문하기", action: prepareQuestion)
                        .buttonStyle(.borderedProminent)
                        .tint(Palette.primary)
                        .disabled(selectedIDs.isEmpty || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                editorialSectionHeader("질문")
            }
            if running == nil, let result {
                Section {
                    answerContent(result)
                } header: {
                    editorialSectionHeader("답변")
                }
            }
            Section {
                switch archive {
                case .loading:
                    ProgressView("저장된 회의를 불러오는 중…")
                case .ready(let entries):
                    if entries.isEmpty {
                        Text("저장된 회의가 없습니다.").foregroundStyle(Palette.mutedForeground)
                    }
                    ForEach(entries, content: archiveRow)
                case .unavailable:
                    Text("저장된 회의 목록을 불러오지 못했습니다.").foregroundStyle(Palette.mutedForeground)
                    Button("다시 시도") {
                        archive = .loading
                        archiveReload += 1
                    }
                }
            } header: {
                editorialSectionHeader("저장된 회의 · \(selectedIDs.count)개 선택")
            }
        }
        .formStyle(.grouped)
        .editorialSheetChrome()
    }

    @ViewBuilder
    private func archiveRow(_ entry: MeetingHistoryEntry) -> some View {
        let selection = Binding {
            selectedIDs.contains(entry.id)
        } set: { selected in
            if selected { selectedIDs.insert(entry.id) } else { selectedIDs.remove(entry.id) }
            clearRequest()
        }
        #if os(macOS)
        Toggle(isOn: selection) { archiveLabel(entry) }
            .toggleStyle(.checkbox)
        #else
        Button {
            selection.wrappedValue.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selection.wrappedValue ? "checkmark.square.fill" : "square")
                    .foregroundStyle(Palette.primary)
                    .accessibilityHidden(true)
                archiveLabel(entry)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(selection.wrappedValue ? Text("선택됨") : Text("선택 안 됨"))
        #endif
    }

    private func archiveLabel(_ entry: MeetingHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: entry.title)
            Text(historyDate(entry.savedAt))
                .font(Typography.meta)
                .foregroundStyle(Palette.mutedForeground)
        }
    }

    private func confirmation(_ approval: Approval) -> some View {
        Form {
            Section {
                LabeledContent("제공자", value: approval.settings.provider.label)
                LabeledContent("모델", value: approval.settings.model)
                LabeledContent("서버 주소") {
                    Text(verbatim: approval.receiver).textSelection(.enabled)
                }
                Button("전송하지 않기", role: .cancel) { self.approval = nil }
            } header: {
                editorialSectionHeader("전송 대상")
            }
            Section {
                Text(verbatim: approval.request.input.question).textSelection(.enabled)
                Text("이 질문과 아래 문단의 전사·최신 번역, 이번 요청에서만 쓰는 회의 번호와 문단 코드만 보냅니다. 사본 제목과 저장 날짜는 전송하지 않습니다. 회의 ID, 메모, 오디오, 요약·회의록 및 다른 사본도 보내지 않습니다.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
            } header: {
                editorialSectionHeader("전송할 질문")
            }
            ForEach(approval.request.references) { reference in
                let passage = reference.passage
                Section {
                    if let meeting = passage.meeting {
                        Text("요청용 회의 \(meeting) · 문단 코드 \(passage.id)")
                            .font(Typography.meta)
                            .foregroundStyle(Palette.mutedForeground)
                    }
                    passageText("전사", passage.source)
                    if let translation = passage.translation {
                        passageText("최신 번역", translation)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: reference.entry.title)
                        Text("문단 \(passage.number) · \(historyDate(reference.entry.savedAt))")
                            .font(Typography.meta)
                    }
                }
            }
            Section {
                Button("전송 및 답변 받기") { approve(approval) }
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.primary)
            }
        }
        .formStyle(.grouped)
        .editorialSheetChrome()
    }

    private func passageText(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(Palette.mutedForeground)
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func answerContent(_ result: Result) -> some View {
        switch result {
        case .message(let message):
            Text(message).foregroundStyle(Palette.mutedForeground)
        case .answer(let request, let answer):
            Text(verbatim: answer.text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            ForEach(answer.citations) { reference in
                Button {
                    openCitation(reference, for: request)
                } label: {
                    let passage = reference.passage
                    VStack(alignment: .leading, spacing: 4) {
                        Label { Text(verbatim: reference.entry.title) } icon: { Image(systemName: "arrow.up.right") }
                            .font(.headline)
                        HStack(spacing: 6) {
                            if let number = passage.meeting {
                                Text("회의 \(number) · 문단 \(passage.number) · \(passage.translation == nil ? "전사" : "번역")")
                                    .editorialTag(foreground: Palette.primary)
                            }
                            Text(historyDate(reference.entry.savedAt))
                                .font(Typography.meta)
                                .foregroundStyle(Palette.mutedForeground)
                        }
                        Text(verbatim: passage.translation ?? passage.source)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(EditorialPressButtonStyle())
                .accessibilityHint("저장된 사본에서 이 문단 열기")
            }
        }
    }

    private var citationPresented: Binding<Bool> {
        Binding {
            destination != nil
        } set: { presented in
            guard !presented, destination != nil else { return }
            destination = nil
            if case .answer(let request, _) = result {
                let id = UUID()
                startWork(id, label: "근거를 다시 확인하는 중…") {
                    _ = await checkScope(request, workID: id, staleMessage: Self.staleEvidence)
                }
            }
        }
    }

    private func loadArchive() async {
        do {
            let entries = try await MeetingHistoryStore.local.list()
            guard !Task.isCancelled else { return }
            archive = .ready(entries)
            selectedIDs.formIntersection(entries.lazy.map(\.id))
        } catch {
            guard !Task.isCancelled else { return }
            archive = .unavailable
            selectedIDs.removeAll()
        }
    }

    private func prepareQuestion() {
        guard running == nil, approval == nil else { return }
        let id = UUID()
        let selected = selectedIDs
        let text = question
        let settings = RefineSettings.current(.meeting)
        questionFocused = false
        result = nil
        startWork(id, label: "관련 문단을 찾는 중…") {
            do {
                let request = try await HistoryQuestion.prepare(text, selected: selected, store: .local, requestID: id)
                guard isRunning(id) else { return }
                guard let request else {
                    result = .message(Self.noEvidence)
                    return
                }
                if settings.provider == .onDevice {
                    running?.label = "답변을 만드는 중…"
                    await respond(to: request, settings: settings)
                } else if let receiver = Self.receiver(for: settings),
                          !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    approval = Approval(request: request, settings: settings, receiver: receiver)
                } else {
                    result = .message(Self.unavailable)
                }
            } catch let error as HistoryQuestion.RequestError {
                guard isRunning(id) else { return }
                result = .message(error.localizedDescription)
                archiveReload += 1
            } catch {
                guard isRunning(id) else { return }
                result = .message("선택한 회의의 근거를 불러오지 못했습니다.")
                archiveReload += 1
            }
        }
    }

    private static func receiver(for settings: RefineSettings) -> String? {
        switch settings.provider {
        case .onDevice: nil
        case .openAI: "https://api.openai.com/v1"
        case .claude: "https://api.anthropic.com/v1"
        case .local: localServerURL(settings.baseURL)?.absoluteString
        }
    }

    private func approve(_ approval: Approval) {
        let request = approval.request
        guard self.approval?.request.id == request.id, running == nil else { return }
        self.approval = nil
        startWork(request.id, label: "근거를 확인하고 답변을 만드는 중…") {
            await respond(to: request, settings: approval.settings)
        }
    }

    private func respond(to request: HistoryQuestion.Request, settings: RefineSettings) async {
        let staleMessage = settings.provider == .onDevice ? Self.staleEvidence
            : "전송하기 전에 선택한 회의 기록이 바뀌었습니다. 다시 질문하고 보낼 내용을 확인해 주세요."
        guard await checkScope(request, workID: request.id, staleMessage: staleMessage), isRunning(request.id) else { return }
        do {
            let answer = try await HistoryQuestion.respond(to: request, settings: settings)
            guard isRunning(request.id) else { return }
            guard await checkScope(request, workID: request.id, staleMessage: Self.staleEvidence), isRunning(request.id) else { return }
            result = answer.map { .answer(request, $0) } ?? .message(Self.noEvidence)
        } catch let error as MeetingQuestion.QuestionError {
            guard isRunning(request.id) else { return }
            result = .message(error.localizedDescription)
        } catch {
            guard isRunning(request.id) else { return }
            result = .message(Self.unavailable)
        }
    }

    private func openCitation(_ reference: HistoryQuestion.Reference, for request: HistoryQuestion.Request) {
        guard running == nil else { return }
        let id = UUID()
        startWork(id, label: "인용 근거를 확인하는 중…") {
            guard await checkScope(request, workID: id, staleMessage: Self.staleEvidence), isRunning(id) else { return }
            destination = reference
        }
    }

    private func checkScope(_ request: HistoryQuestion.Request, workID: UUID, staleMessage: String) async -> Bool {
        do {
            let current = try await HistoryQuestion.isCurrent(request, store: .local)
            guard isRunning(workID) else { return false }
            if current, request.selectedIDs == selectedIDs { return true }
            result = .message(staleMessage)
        } catch let error as HistoryQuestion.RequestError {
            guard isRunning(workID) else { return false }
            result = .message(error.localizedDescription)
        } catch {
            guard isRunning(workID) else { return false }
            result = .message("선택한 회의의 근거를 확인하지 못했습니다. 다시 질문해 주세요.")
        }
        archiveReload += 1
        return false
    }

    private func startWork(_ id: UUID, label: String, action: @escaping @MainActor () async -> Void) {
        stopWork()
        running = Running(id: id, label: label, task: Task {
            defer { if running?.id == id { running = nil } }
            guard isRunning(id) else { return }
            await action()
        })
    }

    private func isRunning(_ id: UUID) -> Bool {
        !Task.isCancelled && running?.id == id
    }

    private func stopWork() {
        running?.task.cancel()
        running = nil
    }

    private func clearRequest() {
        stopWork()
        approval = nil
        result = nil
    }
}
