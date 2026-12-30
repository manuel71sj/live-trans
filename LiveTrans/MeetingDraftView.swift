import SwiftUI

struct MeetingDraftView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var kind: MeetingDraft.Kind = .summary
    @State private var version: Version = .accepted
    @State private var sheet: Sheet?
    @State private var generation: Generation?
    @State private var failures: [MeetingDraft.Kind: String] = [:]
    @State private var adoption: Editor?

    let model: SessionModel
    let openParagraph: (UUID) -> Void

    var body: some View {
        let activeGeneration = generation
        NavigationStack {
            Group {
                if let session = model.sessionID {
                    let editor = Editor(session: session, kind: kind, version: version)
                    draftForm(editor, generating: activeGeneration?.request.kind == kind)
                } else {
                    ContentUnavailableView("열려 있는 회의가 없습니다", systemImage: "text.page")
                }
            }
            .navigationTitle("회의 요약 및 회의록")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") {
                        generation = nil
                        dismiss()
                    }
                }
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .generation(let request):
                GenerationConfirmation(request: request) { includeNotes in
                    beginGeneration(request, includeNotes: includeNotes)
                }
            case .item(let edit):
                ItemEditor(edit: edit, save: { saveItem($0, edit: edit) }, delete: { deleteItem(edit) })
            }
        }
        .alert("기존 편집본을 대체할까요?", isPresented: Binding {
            adoption != nil
        } set: { presented in
            if !presented { adoption = nil }
        }, presenting: adoption) { editor in
            Button("대체하고 채택", role: .destructive) { adopt(editor) }
            Button("취소", role: .cancel) {}
        } message: { editor in
            Text("제안으로 현재 \(editor.kind.label) 편집본을 대체합니다. 기존 편집 내용은 남지 않습니다.")
        }
        .task(id: activeGeneration?.request.id) {
            if let activeGeneration { await generate(activeGeneration) }
        }
        .onChange(of: model.sessionID) {
            generation = nil
            sheet = nil
            adoption = nil
            failures.removeAll()
            version = .accepted
        }
        .onDisappear { generation = nil }
        #if os(macOS)
        .frame(width: 600, height: 580)
        #endif
    }

    private func draftForm(_ editor: Editor, generating: Bool) -> some View {
        Form {
            Section {
                Picker("문서 종류", selection: $kind) {
                    ForEach(MeetingDraft.Kind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                Picker("편집본 또는 제안", selection: $version) {
                    Text("편집본").tag(Version.accepted)
                    Text("제안").tag(Version.proposal)
                }
                .pickerStyle(.segmented)
            }
            generationControls
            if editor.version == .accepted {
                draftSections(model.meetingDrafts[editor.kind] ?? MeetingDraft(), editor: editor)
            } else if let proposal = model.meetingProposals[editor.kind] {
                Section {
                    HStack(spacing: 8) {
                        Text("AI 제안")
                            .editorialStatusBadge(color: Palette.draft)
                        Spacer(minLength: 8)
                        Button("제안 채택") {
                            if model.meetingDrafts[editor.kind]?.items.isEmpty == false {
                                adoption = editor
                            } else {
                                adopt(editor)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Palette.primary)
                        .disabled(generating || proposal.items.isEmpty)
                    }
                } footer: {
                    Text("제안은 따로 편집할 수 있습니다. 채택하기 전까지 편집본은 바뀌지 않습니다.")
                        .foregroundStyle(Palette.mutedForeground)
                }
                draftSections(proposal, editor: editor)
            } else if !generating {
                Section {
                    Text("아직 제안이 없습니다. 제안을 생성하거나 편집본에서 직접 작성하세요.")
                        .foregroundStyle(Palette.mutedForeground)
                }
            }
        }
        .formStyle(.grouped)
        .editorialSheetChrome()
    }

    @ViewBuilder
    private var generationControls: some View {
        Section {
            if let generation, generation.request.kind == kind {
                ProgressView("제안 생성 중…")
                Button("생성 취소", role: .cancel) { self.generation = nil }
            } else {
                Button(failures[kind] != nil ? "다시 시도" : generationLabel, action: prepareGeneration)
                    .disabled(generation != nil || model.blocks.isEmpty)
                if model.blocks.isEmpty {
                    Text("근거로 사용할 전사 문단이 생기면 제안을 생성할 수 있습니다.")
                        .font(.callout)
                        .foregroundStyle(Palette.mutedForeground)
                }
            }
            if let failure = failures[kind] {
                Text("생성 실패: \(failure)")
                    .font(.callout)
                    .foregroundStyle(Palette.draft)
            }
        }
    }

    private var generationLabel: String {
        model.meetingProposals[kind] == nil ? "제안 생성" : "제안 다시 생성"
    }

    private func draftSections(_ draft: MeetingDraft, editor: Editor) -> some View {
        let blockOrdinals = Dictionary(uniqueKeysWithValues: model.blocks.enumerated().lazy.map { ($0.element.id, $0.offset + 1) })
        let itemsBySection = Dictionary(grouping: draft.items, by: \.section)
        return ForEach(editor.kind.sections) { section in
            Section {
                ForEach(itemsBySection[section] ?? []) { item in
                    itemRow(item, editor: editor, blockOrdinals: blockOrdinals)
                }
                Button {
                    sheet = .item(ItemEdit(editor: editor, item: MeetingDraft.Item(section: section), isNew: true))
                } label: {
                    Label("항목 추가", systemImage: "plus")
                }
                .disabled(!canEdit(editor))
            } header: {
                editorialSectionHeader(section.label)
            }
        }
    }

    private func itemRow(_ item: MeetingDraft.Item, editor: Editor, blockOrdinals: [UUID: Int]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                sheet = .item(ItemEdit(editor: editor, item: item, isNew: false))
            } label: {
                HStack(alignment: .top) {
                    Text(item.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .multilineTextAlignment(.leading)
                    Image(systemName: "pencil")
                        .foregroundStyle(Palette.mutedForeground)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("이 항목 편집")
            .disabled(!canEdit(editor))
            if item.section == .actions {
                LabeledContent("담당자", value: item.assignee.isEmpty ? "미확인" : item.assignee)
                LabeledContent("기한", value: item.due.isEmpty ? "미확인" : item.due)
            }
            ForEach(item.references, id: \.self) { id in
                if let ordinal = blockOrdinals[id] {
                    Button {
                        guard model.sessionID == editor.session else { return }
                        generation = nil
                        openParagraph(id)
                    } label: {
                        Label("근거 문단 \(ordinal)", systemImage: "text.quote")
                            .editorialTag(foreground: Palette.primary)
                    }
                    .buttonStyle(EditorialPressButtonStyle())
                    .accessibilityHint("본창에서 이 문단 열기")
                }
            }
        }
    }

    private func canEdit(_ editor: Editor) -> Bool {
        model.sessionID == editor.session && (editor.version == .accepted || generation?.request.kind != editor.kind)
    }

    private func changeDraft(_ editor: Editor, _ change: (inout MeetingDraft) -> Void) {
        guard canEdit(editor) else { return }
        let isProposal = editor.version == .proposal
        let existing = isProposal ? model.meetingProposals[editor.kind] : model.meetingDrafts[editor.kind]
        guard !isProposal || existing != nil else { return }
        var draft = existing ?? MeetingDraft()
        change(&draft)
        model.saveMeetingDraft(draft, kind: editor.kind, session: editor.session, proposal: isProposal)
        sheet = nil
    }

    private func saveItem(_ item: MeetingDraft.Item, edit: ItemEdit) {
        changeDraft(edit.editor) { draft in
            if edit.isNew {
                draft.items.append(item)
            } else if let index = draft.items.firstIndex(where: { $0.id == item.id }) {
                draft.items[index] = item
            }
        }
    }

    private func deleteItem(_ edit: ItemEdit) {
        changeDraft(edit.editor) { $0.items.removeAll { $0.id == edit.item.id } }
    }

    private func adopt(_ editor: Editor) {
        guard canEdit(editor), model.meetingProposals[editor.kind]?.items.isEmpty == false else { return }
        model.adoptMeetingProposal(kind: editor.kind, session: editor.session)
        version = .accepted
    }

    private func prepareGeneration() {
        guard let snapshot = model.snapshot() else { return }
        let request = GenerationRequest(kind: kind, snapshot: snapshot, settings: .current(.meeting),
                                        replacesProposal: model.meetingProposals[kind] != nil)
        sheet = .generation(request)
    }

    private func beginGeneration(_ request: GenerationRequest, includeNotes: Bool) {
        guard model.sessionID == request.snapshot.id, generation == nil else { return }
        sheet = nil
        failures[request.kind] = nil
        version = .proposal
        generation = Generation(request: request, includeNotes: includeNotes)
    }

    private func generate(_ generation: Generation) async {
        let request = generation.request
        guard isCurrent(request) else { return }
        defer {
            if self.generation?.request.id == request.id { self.generation = nil }
        }
        do {
            let approved = try MeetingDraftGenerator.Input(snapshot: request.snapshot, includeNotes: generation.includeNotes)
            func latestInput() -> MeetingDraftGenerator.Input? {
                guard let current = model.snapshot() else { return nil }
                return try? MeetingDraftGenerator.Input(snapshot: current, includeNotes: generation.includeNotes)
            }
            if request.settings.provider != .onDevice, latestInput() != approved {
                failures[request.kind] = "확인 뒤 전사나 선택한 메모가 바뀌었습니다. 새 범위를 확인하고 다시 생성해 주세요."
                return
            }
            let draft = try await MeetingDraftGenerator.generate(kind: request.kind, input: approved,
                                                                 target: request.snapshot.targetLanguage, settings: request.settings)
            guard isCurrent(request) else { return }
            guard let latest = latestInput(), approved.hasSameEvidence(as: latest, for: draft) else {
                failures[request.kind] = "생성 중 근거 문단이나 선택한 메모가 바뀌었습니다. 기존 제안을 유지합니다."
                return
            }
            model.saveMeetingDraft(draft, kind: request.kind, session: request.snapshot.id, proposal: true)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(request) else { return }
            failures[request.kind] = error.localizedDescription
        }
    }

    private func isCurrent(_ request: GenerationRequest) -> Bool {
        !Task.isCancelled && model.sessionID == request.snapshot.id && generation?.request.id == request.id
    }

    private enum Version: Hashable { case accepted, proposal }

    private struct Editor {
        let session: UUID
        let kind: MeetingDraft.Kind
        let version: Version
    }

    private struct GenerationRequest {
        let id = UUID()
        let kind: MeetingDraft.Kind
        let snapshot: SessionModel.Snapshot
        let settings: RefineSettings
        let replacesProposal: Bool
    }

    private struct Generation {
        let request: GenerationRequest
        let includeNotes: Bool
    }

    private struct ItemEdit {
        let editor: Editor
        let item: MeetingDraft.Item
        let isNew: Bool
    }

    private enum Sheet: Identifiable {
        case generation(GenerationRequest)
        case item(ItemEdit)

        var id: UUID {
            switch self {
            case .generation(let request): request.id
            case .item(let edit): edit.item.id
            }
        }
    }

    private struct ItemEditor: View {
        @Environment(\.dismiss) private var dismiss
        @FocusState private var contentFocused: Bool
        @State private var item: MeetingDraft.Item
        let edit: ItemEdit
        let save: (MeetingDraft.Item) -> Void
        let delete: () -> Void

        init(edit: ItemEdit, save: @escaping (MeetingDraft.Item) -> Void, delete: @escaping () -> Void) {
            self.edit = edit
            self.save = save
            self.delete = delete
            _item = State(initialValue: edit.item)
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        TextField("내용", text: $item.text, axis: .vertical)
                            .lineLimit(3...8)
                            .focused($contentFocused)
                        if item.section == .actions {
                            LabeledContent("담당자") {
                                TextField("담당자", text: $item.assignee, prompt: Text("미확인"))
                                    .labelsHidden()
                            }
                            LabeledContent("기한") {
                                TextField("기한", text: $item.due, prompt: Text("미확인"))
                                    .labelsHidden()
                            }
                        }
                    }
                    if !edit.isNew {
                        Section {
                            Button("항목 삭제", role: .destructive, action: delete)
                        }
                    }
                }
                .formStyle(.grouped)
                .editorialSheetChrome()
                .textFieldStyle(.roundedBorder)
                .navigationTitle(edit.isNew ? "\(item.section.label) 항목 추가" : "\(item.section.label) 항목 편집")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("취소") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(edit.editor.version == .proposal ? "제안에 반영" : "편집본에 반영") {
                            var updated = item
                            updated.text = updated.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            updated.assignee = updated.assignee.trimmingCharacters(in: .whitespacesAndNewlines)
                            updated.due = updated.due.trimmingCharacters(in: .whitespacesAndNewlines)
                            save(updated)
                        }
                        .disabled(!item.text.contains { !$0.isWhitespace })
                    }
                }
            }
            .onAppear { contentFocused = true }
            #if os(macOS)
            .frame(width: 470, height: 400)
            #endif
        }
    }

    private struct GenerationConfirmation: View {
        @Environment(\.dismiss) private var dismiss
        @State private var includeNotes = false
        let request: GenerationRequest
        let confirm: (Bool) -> Void

        private var usesExternalProvider: Bool { request.settings.provider != .onDevice }

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        LabeledContent("제공자", value: request.settings.provider.label)
                        if !request.settings.model.isEmpty {
                            LabeledContent("모델", value: request.settings.model)
                        }
                        if request.settings.provider == .local {
                            LabeledContent("서버 주소", value: localServerURL(request.settings.baseURL)?.absoluteString ?? "올바른 주소를 설정하세요")
                        }
                    } header: {
                        editorialSectionHeader("생성에 사용할 모델")
                    }
                    Section {
                        Text("현재 회의 전사의 문단별 최신 텍스트(교정·편집 반영)와 근거 문단 표식을 사용합니다.")
                        if request.snapshot.notes.contains(where: { !$0.isWhitespace }) {
                            Toggle("이번 요청에 회의 메모 포함", isOn: $includeNotes)
                            Text("메모는 참고 문맥으로만 쓰이며 인용 근거가 되지 않습니다.")
                                .font(.callout)
                                .foregroundStyle(Palette.mutedForeground)
                        }
                        if usesExternalProvider {
                            Text("다른 전사 버전, 번역, 오디오, 편집본이나 제안, 다른 회의는 보내지 않습니다.")
                                .font(.callout)
                                .foregroundStyle(Palette.mutedForeground)
                        }
                    } header: {
                        editorialSectionHeader(usesExternalProvider ? "제공자에게 보낼 회의 데이터" : "모델에 제공할 회의 데이터")
                    }
                    Section {
                        Text(request.replacesProposal
                             ? "생성에 성공하면 기존 제안과 제안에 한 수정만 대체됩니다. 편집본은 그대로 남습니다."
                             : "결과는 제안으로 열립니다. 채택하기 전까지 편집본은 바뀌지 않습니다.")
                            .font(.callout)
                            .foregroundStyle(Palette.mutedForeground)
                    }
                }
                .formStyle(.grouped)
                .editorialSheetChrome()
                .navigationTitle("\(request.kind.label) 제안 \(request.replacesProposal ? "다시 생성" : "생성")")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("취소", role: .cancel) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(usesExternalProvider ? "전송 및 생성" : "생성") { confirm(includeNotes) }
                            .disabled(request.settings.provider == .local && localServerURL(request.settings.baseURL) == nil)
                    }
                }
            }
            #if os(macOS)
            .frame(width: 470, height: 480)
            #endif
        }
    }
}
