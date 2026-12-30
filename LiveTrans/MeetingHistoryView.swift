import SwiftUI

struct MeetingHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [MeetingHistoryEntry] = []
    @State private var listStatus = ListStatus.loading
    @State private var mutation: Mutation?
    @State private var savedCopy = false
    @State private var failure: String?
    @State private var renameTarget: MeetingHistoryEntry?
    @State private var renameConflict = false
    @State private var deleteTarget: MeetingHistoryEntry?
    @State private var historySearchTerm: String?

    let model: SessionModel
    let suggestedTitle: String

    init(model: SessionModel, suggestedTitle: String = "회의 기록") {
        self.model = model
        self.suggestedTitle = suggestedTitle
    }

    private enum ListStatus: Equatable { case loading, ready, failed(String) }
    private enum Mutation { case save, delete }

    private var canSave: Bool {
        model.sessionID != nil && (
            !model.blocks.isEmpty || model.notes.contains { !$0.isWhitespace } ||
            model.meetingDrafts.values.contains { !$0.items.isEmpty }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                HStack(spacing: 0) {
                    NavigationLink {
                        MeetingHistorySearchView(submittedTerm: $historySearchTerm)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("이력 검색", systemImage: "magnifyingglass")
                                .font(Typography.label)
                                .foregroundStyle(Palette.foreground)
                            Text("저장된 전사·메모 전문 검색")
                                .font(Typography.caption)
                                .foregroundStyle(Palette.mutedForeground)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(EditorialPressButtonStyle())
                    .disabled(mutation != nil)

                    Palette.rule.frame(width: 1)

                    NavigationLink {
                        MeetingHistoryQuestionView()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("여러 회의에 질문", systemImage: "questionmark.bubble")
                                .font(Typography.label)
                                .foregroundStyle(Palette.foreground)
                            Text("선택한 회의 기록에 근거 질의")
                                .font(Typography.caption)
                                .foregroundStyle(Palette.mutedForeground)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(EditorialPressButtonStyle())
                    .disabled(mutation != nil)
                }
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Palette.rule, lineWidth: 1)
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 6, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                Section {
                    saveControls
                        .listRowBackground(Palette.surface)
                } header: {
                    editorialSectionHeader("현재 회의")
                }

                Section {
                    savedMeetings
                        .listRowBackground(Palette.surface)
                } header: {
                    editorialSectionHeader("저장된 회의")
                }
            }
            .listStyle(.plain)
            .editorialSheetChrome()
            .navigationTitle("회의 이력")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }.disabled(mutation != nil)
                }
            }
            .sheet(item: $renameTarget, onDismiss: {
                if renameConflict {
                    renameConflict = false
                    failure = HistoryError.changeFailed.localizedDescription
                }
            }) { entry in
                MeetingHistoryRenameView(entry: entry) { title in
                    do {
                        try await MeetingHistoryStore.local.rename(entry, title: title)
                    } catch HistoryError.changeFailed {
                        await loadHistory()
                        renameConflict = true
                        throw HistoryError.changeFailed
                    }
                    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                        entries[index] = MeetingHistoryEntry(id: entry.id, title: title, savedAt: entry.savedAt)
                    }
                }
            }
            .alert("이 회의 기록을 삭제할까요?", isPresented: Binding {
                deleteTarget != nil
            } set: { presented in
                if !presented { deleteTarget = nil }
            }, presenting: deleteTarget) { entry in
                Button("삭제", role: .destructive) { delete(entry) }
                Button("취소", role: .cancel) {}
            } message: { entry in
                Text("\(entry.title)\n저장 시각: \(historyDate(entry.savedAt))\n삭제한 기록은 복구할 수 없습니다.")
            }
            .task { await loadHistory() }
        }
        .alert("회의 이력 작업 실패", isPresented: Binding {
            failure != nil
        } set: { presented in
            if !presented { failure = nil }
        }, presenting: failure) { _ in
            Button("확인", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .interactiveDismissDisabled(mutation != nil)
        #if os(macOS)
        .frame(width: 560, height: 540)
        #endif
    }

    private var saveControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: save) {
                    Label("회의 저장", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.primary)
                .disabled(!canSave || listStatus == .loading || mutation != nil)
                if mutation == .save {
                    ProgressView().controlSize(.small).accessibilityLabel("회의 저장 중")
                }
            }
            Text("저장을 누를 때마다 현재 내용의 별도 사본을 이 기기에 보관합니다. 기존 기록은 바뀌지 않습니다.")
                .font(.callout)
                .foregroundStyle(Palette.mutedForeground)
            if !canSave {
                Text("저장할 전사 문단, 메모 또는 요약·회의록 편집본이 없습니다.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
            }
            if savedCopy {
                Label("회의 사본을 저장했습니다.", systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(Palette.primary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var savedMeetings: some View {
        switch listStatus {
        case .loading:
            ProgressView("회의 이력을 불러오는 중…")
        case .failed(let message):
            Text(message).foregroundStyle(Palette.mutedForeground)
            Button("다시 시도") {
                listStatus = .loading
                Task { await loadHistory() }
            }
        case .ready:
            if entries.isEmpty {
                Text("저장된 회의가 없습니다.").foregroundStyle(Palette.mutedForeground)
            } else {
                ForEach(entries) { entry in
                    meetingRow(entry).disabled(mutation != nil)
                }
            }
        }
    }

    private func meetingRow(_ entry: MeetingHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            NavigationLink {
                ArchivedMeetingView(entry: entry)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).font(.headline).foregroundStyle(Palette.foreground).lineLimit(2)
                    Text(historyDate(entry.savedAt)).font(Typography.meta).foregroundStyle(Palette.mutedForeground)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("저장된 회의 사본 보기")
            HStack(spacing: 14) {
                Button {
                    renameTarget = entry
                } label: {
                    Label("제목 변경", systemImage: "pencil")
                }
                .foregroundStyle(Palette.primary)
                Button(role: .destructive) {
                    deleteTarget = entry
                } label: {
                    Label("삭제", systemImage: "trash")
                }
                .foregroundStyle(Palette.onAir)
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(.vertical, 4)
    }

    private func loadHistory() async {
        do {
            let saved = try await MeetingHistoryStore.local.list()
            guard !Task.isCancelled else { return }
            entries = saved
            listStatus = .ready
        } catch {
            guard !Task.isCancelled else { return }
            listStatus = .failed(error.localizedDescription)
        }
    }

    private func save() {
        guard canSave, listStatus != .loading, mutation == nil, let snapshot = model.snapshot() else { return }
        let frozen = MeetingHistorySnapshot(snapshot: snapshot, drafts: model.meetingDrafts)
        mutation = .save
        savedCopy = false
        Task {
            defer { mutation = nil }
            do {
                let entry = try await MeetingHistoryStore.local.save(frozen, title: suggestedTitle)
                savedCopy = true
                if listStatus == .ready {
                    let index = entries.firstIndex { $0.savedAt <= entry.savedAt } ?? entries.endIndex
                    entries.insert(entry, at: index)
                } else {
                    listStatus = .loading
                    await loadHistory()
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func delete(_ entry: MeetingHistoryEntry) {
        mutation = .delete
        savedCopy = false
        Task {
            defer { mutation = nil }
            do {
                try await MeetingHistoryStore.local.delete(entry)
                entries.removeAll { $0.id == entry.id }
            } catch HistoryError.changeFailed {
                await loadHistory()
                failure = HistoryError.changeFailed.localizedDescription
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct MeetingHistorySearchView: View {
    @FocusState private var searchFocused: Bool
    @Binding private var submittedTerm: String?
    @State private var query: String
    @State private var status = Status.idle
    @State private var archiveChanged = false
    @State private var requestTask: Task<Void, Never>?

    init(submittedTerm: Binding<String?>) {
        _submittedTerm = submittedTerm
        _query = State(initialValue: submittedTerm.wrappedValue ?? "")
    }

    private enum Action: Equatable { case search, rebuild }

    private enum Status {
        case idle
        case running(Action)
        case results([MeetingHistorySearchHit], indexRebuilt: Bool)
        case failed(Action, String)
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var isRebuilding: Bool {
        if case .running(.rebuild) = status { true } else { false }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("제목·원문·번역·회의록 검색", text: Binding(get: { query }, set: changeQuery))
                        .textFieldStyle(.roundedBorder)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .onSubmit { start(.search) }
                        .disabled(isRebuilding)
                    Button("검색") { start(.search) }
                        .buttonStyle(.bordered)
                        .disabled(term.isEmpty || requestTask != nil)
                }
                Button("색인 다시 만들기") { start(.rebuild) }
                    .buttonStyle(.bordered)
                    .disabled(isRebuilding)
                Text("이 기기에 보관된 회의의 검색 색인만 다시 만듭니다. 저장된 회의는 바뀌지 않습니다.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
            }
            .padding()
            .background(Palette.background)
            Palette.rule.frame(height: 1)
            results
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.surface)
        }
        .tint(Palette.primary)
        .navigationTitle("이력 검색")
        .onAppear {
            let idle: Bool = if case .idle = status { true } else { false }
            if submittedTerm == term, !term.isEmpty, archiveChanged || idle {
                archiveChanged = false
                start(.search)
            } else if term.isEmpty {
                #if os(macOS)
                searchFocused = true
                #endif
            }
        }
        .onDisappear {
            if requestTask != nil { resetSearch() }
        }
    }

    @ViewBuilder
    private var results: some View {
        switch status {
        case .idle:
            searchPrompt
        case .running(let action):
            ProgressView(action == .rebuild ? "검색 색인을 다시 만드는 중…" : "회의 이력을 검색하는 중…")
        case .results(let hits, let indexRebuilt):
            VStack(spacing: 0) {
                if indexRebuilt {
                    Label("검색 색인을 다시 만들었습니다.", systemImage: "checkmark.circle")
                        .font(.callout)
                        .padding(.horizontal)
                }
                if term.isEmpty {
                    searchPrompt
                } else if hits.isEmpty {
                    ContentUnavailableView("일치하는 회의 기록이 없습니다", systemImage: "magnifyingglass")
                } else {
                    List(hits) { hit in
                        resultRow(hit)
                            .listRowBackground(Palette.surface)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(Palette.surface)
                }
            }
        case .failed(let action, let message):
            ContentUnavailableView {
                Label(action == .rebuild ? "검색 색인을 다시 만들지 못했습니다" : "회의 이력을 검색하지 못했습니다",
                      systemImage: "exclamationmark.circle")
            } description: {
                Text(message)
            } actions: {
                Button("다시 시도") { start(action) }
            }
        }
    }

    private var searchPrompt: some View {
        ContentUnavailableView("검색어를 입력하세요", systemImage: "magnifyingglass")
    }

    private func resultRow(_ hit: MeetingHistorySearchHit) -> some View {
        NavigationLink {
            ArchivedMeetingView(
                entry: hit.entry,
                paragraphDestination: hit.paragraphID.map { .init(id: $0, field: hit.field) },
                onAmendmentApplied: { archiveChanged = true }
            )
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(hit.field == .title ? hit.text : hit.entry.title).font(.headline).foregroundStyle(Palette.foreground)
                Text("\(hit.field.label) · \(historyDate(hit.entry.savedAt))")
                    .font(Typography.meta)
                    .foregroundStyle(Palette.mutedForeground)
                if hit.field != .title {
                    Text(hit.text).lineLimit(nil)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .padding(.vertical, 4)
        }
        .accessibilityHint("저장된 회의 사본 보기")
    }

    private func changeQuery(_ value: String) {
        let previousTerm = term
        query = value
        if term != previousTerm {
            submittedTerm = nil
            resetSearch()
        }
    }

    private func resetSearch() {
        requestTask?.cancel()
        requestTask = nil
        status = .idle
    }

    private func start(_ action: Action) {
        let term = term
        guard !isRebuilding, action == .rebuild || (!term.isEmpty && requestTask == nil) else { return }
        submittedTerm = term.isEmpty ? nil : term
        requestTask?.cancel()
        searchFocused = false
        status = .running(action)
        requestTask = Task {
            guard !Task.isCancelled else { return }
            var step = action
            do {
                if action == .rebuild {
                    try await MeetingHistoryStore.local.rebuildSearchIndex()
                    guard !Task.isCancelled else { return }
                    step = .search
                }
                let hits = term.isEmpty ? [] : try await MeetingHistoryStore.local.search(term)
                guard !Task.isCancelled else { return }
                status = .results(hits, indexRebuilt: action == .rebuild)
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed(step, error.localizedDescription)
            }
            requestTask = nil
        }
    }
}

private struct MeetingHistoryRenameView: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var titleFocused: Bool
    @State private var title: String
    @State private var saving = false
    @State private var failure: String?

    let entry: MeetingHistoryEntry
    let save: @MainActor (String) async throws -> Void

    init(entry: MeetingHistoryEntry, save: @escaping @MainActor (String) async throws -> Void) {
        self.entry = entry
        self.save = save
        _title = State(initialValue: entry.title)
    }

    private var cleanedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("회의 제목", text: $title)
                        .focused($titleFocused)
                        .disabled(saving)
                        .onSubmit(changeTitle)
                } footer: {
                    Text("저장 시각: \(historyDate(entry.savedAt))")
                }
                if let failure { Text(failure).foregroundStyle(Palette.onAir) }
            }
            .formStyle(.grouped)
            .editorialSheetChrome()
            .navigationTitle("제목 변경")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("변경", action: changeTitle)
                        .disabled(cleanedTitle.isEmpty || cleanedTitle == entry.title || saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .onAppear { titleFocused = true }
        .frame(width: 380, height: 220)
        #endif
    }

    private func changeTitle() {
        let name = cleanedTitle
        guard !name.isEmpty, name != entry.title, !saving else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await save(name)
                dismiss()
            } catch HistoryError.changeFailed {
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct ArchivedMeetingView: View {
    struct ParagraphDestination {
        let id: UUID
        let field: MeetingHistorySearchHit.Field
    }

    let entry: MeetingHistoryEntry
    let paragraphDestination: ParagraphDestination?
    let expectedEvidence: HistoryQuestion.Reference?
    let onAmendmentApplied: () -> Void
    @State private var archive = Archive.loading
    @State private var amendment: MeetingHistoryAmendment.Source?
    @State private var amended = false
    @State private var recording: MeetingRecordingEntry?
    @State private var recordingTime: Double?
    @State private var retranscribing: SavedMeeting?
    @State private var speakerTarget: MeetingHistorySnapshot.Paragraph?

    private enum Archive { case loading, loaded(SavedMeeting), failed(String) }

    init(entry: MeetingHistoryEntry, paragraphDestination: ParagraphDestination? = nil,
         expectedEvidence: HistoryQuestion.Reference? = nil, onAmendmentApplied: @escaping () -> Void = {}) {
        self.entry = entry
        self.paragraphDestination = paragraphDestination
        self.expectedEvidence = expectedEvidence
        self.onAmendmentApplied = onAmendmentApplied
    }

    private var currentTitle: String {
        if case .loaded(let meeting) = archive { meeting.entry.title } else { entry.title }
    }

    private var recordedSessionID: UUID? {
        if case .loaded(let meeting) = archive { meeting.snapshot.sessionID } else { nil }
    }

    var body: some View {
        Group {
            switch archive {
            case .loading:
                ProgressView("회의 기록을 불러오는 중…")
            case .loaded(let meeting):
                let targetParagraph = amended ? nil : paragraphDestination
                ArchivedMeetingContent(meeting: meeting, paragraphDestination: targetParagraph, recording: recording,
                                       playRecording: { recordingTime = $0 }, retranscribe: { retranscribing = meeting },
                                       editSpeaker: { speakerTarget = $0 }) { target, text in
                    amendment = MeetingHistoryAmendment.Source(entry: meeting.entry, target: target, text: text)
                }
            case .failed(let message):
                ContentUnavailableView {
                    Label("회의 기록을 열지 못했습니다", systemImage: "exclamationmark.circle")
                } description: {
                    Text(message)
                } actions: {
                    Button("다시 시도") {
                        archive = .loading
                        Task { await load() }
                    }
                }
            }
        }
        .navigationTitle(currentTitle)
        .sheet(isPresented: Binding(get: { amendment != nil }, set: { if !$0 { amendment = nil } })) {
            if let amendment {
                MeetingHistoryAmendmentView(source: amendment) { updated in
                    amended = true
                    present(updated)
                    onAmendmentApplied()
                }
            }
        }
        .sheet(isPresented: Binding(get: { recordingTime != nil }, set: { if !$0 { recordingTime = nil } }),
               onDismiss: { Task { await loadRecording() } }) {
            if let recording, let recordingTime {
                MeetingRecordingPlayerView(recordingID: recording.id, startAt: recordingTime)
            }
        }
        .sheet(isPresented: Binding(get: { retranscribing != nil }, set: { if !$0 { retranscribing = nil } })) {
            if let retranscribing {
                MeetingRetranscriptionView(meeting: retranscribing) { updated in
                    amended = true
                    present(updated)
                    onAmendmentApplied()
                }
            }
        }
        .sheet(item: $speakerTarget) { paragraph in
            MeetingSpeakerEditor(channel: paragraph.channel, name: paragraph.speakerName) { name in
                do {
                    let updated = try await MeetingHistoryStore.local.setSpeakerName(
                        name, meetingID: entry.id, paragraphID: paragraph.id, expected: paragraph.speakerName)
                    present(updated)
                } catch MeetingHistorySnapshot.SpeakerNameError.changed {
                    await load()
                    throw MeetingHistorySnapshot.SpeakerNameError.changed
                }
            }
        }
        .task { await load() }
        .task(id: recordedSessionID) { await loadRecording() }
    }

    private func loadRecording() async {
        guard let id = recordedSessionID else { recording = nil; return }
        let match = try? await MeetingRecordingStore.local.entry(id: id)
        guard !Task.isCancelled, recordedSessionID == id else { return }
        recording = match
    }

    private func load() async {
        do {
            let meeting = try await MeetingHistoryStore.local.load(entry.id)
            guard !Task.isCancelled else { return }
            present(meeting)
        } catch {
            guard !Task.isCancelled else { return }
            archive = .failed(error.localizedDescription)
        }
    }

    private func present(_ meeting: SavedMeeting) {
        if !amended, let expectedEvidence, !HistoryQuestion.matches(expectedEvidence, in: meeting) {
            archive = .failed("인용한 근거 문단이 바뀌었습니다. 이전 화면에서 다시 질문해 주세요.")
        } else {
            archive = .loaded(meeting)
        }
    }
}

private struct ArchivedMeetingContent: View {
    let meeting: SavedMeeting
    let paragraphDestination: ArchivedMeetingView.ParagraphDestination?
    let recording: MeetingRecordingEntry?
    let playRecording: (Double) -> Void
    let retranscribe: () -> Void
    let editSpeaker: (MeetingHistorySnapshot.Paragraph) -> Void
    let requestAmendment: (MeetingHistoryAmendment.Target, String) -> Void

    var body: some View {
        let snapshot = meeting.snapshot
        let ordinals = if snapshot.summary != nil || snapshot.minutes != nil {
            Dictionary(uniqueKeysWithValues: snapshot.paragraphs.enumerated().lazy.map { ($0.element.id, $0.offset + 1) })
        } else {
            [UUID: Int]()
        }
        ScrollViewReader { scroll in
            List {
                Section {
                    LabeledContent("저장 시각", value: historyDate(meeting.entry.savedAt))
                    Text("현재 회의와 별개인 보관 사본입니다. 수정안은 직접 적용한 경우에만 반영됩니다.")
                        .font(.callout)
                        .foregroundStyle(Palette.mutedForeground)
                    if let recording, !MeetingRecordingPlayback.shared.isUnavailable(recording.id) {
                        Button("보관된 녹음 재생", systemImage: "play.circle") { playRecording(0) }
                            .buttonStyle(.borderless)
                        if recording.duration > 0 {
                            Button("녹음 다시 전사", systemImage: "waveform") { retranscribe() }
                                .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    editorialSectionHeader("저장 정보")
                }
                .listRowBackground(Palette.surface)
                Section {
                    if snapshot.paragraphs.isEmpty {
                        Text("저장된 전사 문단이 없습니다.").foregroundStyle(Palette.mutedForeground)
                    }
                    ForEach(snapshot.paragraphs.enumerated(), id: \.element.id) { index, paragraph in
                        paragraphRow(paragraph, ordinal: index + 1)
                            .id(paragraph.id)
                    }
                } header: {
                    editorialSectionHeader("전사")
                }
                .listRowBackground(Palette.surface)
                if snapshot.notes.contains(where: { !$0.isWhitespace }) {
                    Section {
                        Text(snapshot.notes)
                    } header: {
                        editorialSectionHeader("메모")
                    }
                    .listRowBackground(Palette.surface)
                }
                draftSection(.summary, draft: snapshot.summary, ordinals: ordinals)
                draftSection(.minutes, draft: snapshot.minutes, ordinals: ordinals)
            }
            .listStyle(.plain)
            .editorialSheetChrome()
            .textSelection(.enabled)
            .task {
                if let paragraphDestination {
                    scroll.scrollTo(paragraphDestination.id, anchor: .top)
                }
            }
        }
    }

    private func paragraphRow(_ paragraph: MeetingHistorySnapshot.Paragraph, ordinal: Int) -> some View {
        let field = paragraphDestination?.id == paragraph.id ? paragraphDestination?.field : nil
        let corrected = paragraph.corrected.flatMap { $0 == paragraph.source ? nil : $0 }
        let edited = paragraph.edited.flatMap { $0 == (paragraph.corrected ?? paragraph.source) ? nil : $0 }
        return VStack(alignment: .leading, spacing: 8) {
            Text("문단 \(ordinal)").font(.headline)
            MeetingSpeakerAttribution(channel: paragraph.channel, name: paragraph.speakerName)
            transcriptText("원문", paragraph.source, highlighted: field == .source && corrected == nil && edited == nil)
            if let corrected {
                transcriptText("교정본", corrected, highlighted: field == .source && edited == nil)
            }
            if let edited {
                transcriptText("편집본", edited, highlighted: field == .source)
            }
            if let translation = paragraph.translation {
                transcriptText("번역", translation, highlighted: field == .translation)
            }
            Text(paragraph.status.label).font(Typography.meta).foregroundStyle(Palette.mutedForeground)
            if let status = paragraph.retranslation.label {
                Text(status).font(Typography.caption).foregroundStyle(Palette.mutedForeground)
            }
            if paragraph.isTranslationOutdated {
                Text("전사 변경 전 번역").font(Typography.caption).foregroundStyle(Palette.draft)
            }
            if let recording, !MeetingRecordingPlayback.shared.isUnavailable(recording.id),
               let start = paragraph.startSeconds, start >= 0, start < recording.duration {
                Button("이 문단 시점 재생", systemImage: "play.circle") { playRecording(start) }
                    .buttonStyle(.borderless)
            }
            Button(paragraph.speakerName == nil ? "화자명 지정" : "화자명 변경", systemImage: "person.crop.circle") {
                editSpeaker(paragraph)
            }
            .buttonStyle(.borderless)
            Button("전사 수정 제안") {
                requestAmendment(.paragraph(paragraph.id), paragraph.edited ?? paragraph.corrected ?? paragraph.source)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func transcriptText(_ label: String, _ value: String, highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if highlighted {
                Label("\(label) · 검색 일치", systemImage: "magnifyingglass")
                    .font(Typography.meta)
                    .foregroundStyle(Palette.primary)
            } else {
                Text(label).font(Typography.caption).foregroundStyle(Palette.mutedForeground)
            }
            Text(value)
        }
        .padding(highlighted ? 6 : 0)
        .background(highlighted ? Palette.primary.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func draftSection(_ kind: MeetingDraft.Kind, draft: MeetingDraft?, ordinals: [UUID: Int]) -> some View {
        if let draft, !draft.items.isEmpty {
            Section {
                ForEach(draft.items) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.section.label).font(Typography.caption).foregroundStyle(Palette.mutedForeground)
                        Text(item.text)
                        if item.section == .actions {
                            LabeledContent("담당자", value: item.assignee.isEmpty ? "미확인" : item.assignee)
                            LabeledContent("기한", value: item.due.isEmpty ? "미확인" : item.due)
                        }
                        let references = item.references.compactMap { ordinals[$0]?.formatted() }
                        if !references.isEmpty {
                            Label("근거 문단 \(references.joined(separator: ", "))", systemImage: "text.quote")
                                .editorialTag(foreground: Palette.primary)
                        }
                        if kind == .minutes {
                            Button("회의록 수정 제안") { requestAmendment(.minutes(item.id), item.text) }
                                .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(Palette.surface)
                }
            } header: {
                editorialSectionHeader(kind.label)
            }
        }
    }
}

private let historyDateFormat = Date.FormatStyle.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3))

func historyDate(_ date: Date) -> String {
    historyDateFormat.format(date)
}
