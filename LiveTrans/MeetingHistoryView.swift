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

    let model: SessionModel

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
                Section("현재 회의") { saveControls }
                Section("저장된 회의") { savedMeetings }
            }
            .listStyle(.plain)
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
                .disabled(!canSave || listStatus == .loading || mutation != nil)
                if mutation == .save {
                    ProgressView().controlSize(.small).accessibilityLabel("회의 저장 중")
                }
            }
            Text("저장을 누를 때마다 현재 내용의 별도 사본을 이 기기에 보관합니다. 기존 기록은 바뀌지 않습니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if !canSave {
                Text("저장할 전사 문단, 메모 또는 요약·회의록 편집본이 없습니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if savedCopy {
                Label("회의 사본을 저장했습니다.", systemImage: "checkmark.circle")
                    .font(.callout)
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
            Text(message).foregroundStyle(.secondary)
            Button("다시 시도") {
                listStatus = .loading
                Task { await loadHistory() }
            }
        case .ready:
            if entries.isEmpty {
                Text("저장된 회의가 없습니다.").foregroundStyle(.secondary)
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
                    Text(entry.title).font(.headline).lineLimit(2)
                    Text(historyDate(entry.savedAt)).font(.caption).foregroundStyle(.secondary)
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
                Button(role: .destructive) {
                    deleteTarget = entry
                } label: {
                    Label("삭제", systemImage: "trash")
                }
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
                let entry = try await MeetingHistoryStore.local.save(frozen, title: "회의 기록")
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
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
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
        .onAppear { titleFocused = true }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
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

private struct ArchivedMeetingView: View {
    let entry: MeetingHistoryEntry
    @State private var archive = Archive.loading

    private enum Archive { case loading, loaded(SavedMeeting), failed(String) }

    private var currentTitle: String {
        if case .loaded(let meeting) = archive { meeting.entry.title } else { entry.title }
    }

    var body: some View {
        Group {
            switch archive {
            case .loading:
                ProgressView("회의 기록을 불러오는 중…")
            case .loaded(let meeting):
                ArchivedMeetingContent(meeting: meeting)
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
        .task { await load() }
    }

    private func load() async {
        do {
            let meeting = try await MeetingHistoryStore.local.load(entry.id)
            guard !Task.isCancelled else { return }
            archive = .loaded(meeting)
        } catch {
            guard !Task.isCancelled else { return }
            archive = .failed(error.localizedDescription)
        }
    }
}

private struct ArchivedMeetingContent: View {
    let meeting: SavedMeeting

    var body: some View {
        let snapshot = meeting.snapshot
        let ordinals = if snapshot.summary != nil || snapshot.minutes != nil {
            Dictionary(uniqueKeysWithValues: snapshot.paragraphs.enumerated().lazy.map { ($0.element.id, $0.offset + 1) })
        } else {
            [UUID: Int]()
        }
        List {
            Section("저장 정보") {
                LabeledContent("저장 시각", value: historyDate(meeting.entry.savedAt))
                Text("보기 전용 사본입니다. 현재 회의는 바뀌지 않습니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("전사") {
                if snapshot.paragraphs.isEmpty {
                    Text("저장된 전사 문단이 없습니다.").foregroundStyle(.secondary)
                }
                ForEach(snapshot.paragraphs.enumerated(), id: \.element.id) { index, paragraph in
                    paragraphRow(paragraph, ordinal: index + 1)
                }
            }
            if snapshot.notes.contains(where: { !$0.isWhitespace }) {
                Section("메모") { Text(snapshot.notes) }
            }
            draftSection(.summary, draft: snapshot.summary, ordinals: ordinals)
            draftSection(.minutes, draft: snapshot.minutes, ordinals: ordinals)
        }
        .listStyle(.plain)
        .textSelection(.enabled)
    }

    private func paragraphRow(_ paragraph: MeetingHistorySnapshot.Paragraph, ordinal: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("문단 \(ordinal)").font(.headline)
            transcriptText("원문", paragraph.source)
            if let corrected = paragraph.corrected, corrected != paragraph.source {
                transcriptText("교정본", corrected)
            }
            if let edited = paragraph.edited, edited != (paragraph.corrected ?? paragraph.source) {
                transcriptText("편집본", edited)
            }
            if let translation = paragraph.translation {
                transcriptText("번역", translation)
            }
            Text(paragraph.status.label).font(.caption).foregroundStyle(.secondary)
            if let status = paragraph.retranslation.label {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if paragraph.isTranslationOutdated {
                Text("전사 변경 전 번역").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func transcriptText(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value)
        }
    }

    @ViewBuilder
    private func draftSection(_ kind: MeetingDraft.Kind, draft: MeetingDraft?, ordinals: [UUID: Int]) -> some View {
        if let draft, !draft.items.isEmpty {
            Section(kind.label) {
                ForEach(draft.items) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.section.label).font(.caption).foregroundStyle(.secondary)
                        Text(item.text)
                        if item.section == .actions {
                            LabeledContent("담당자", value: item.assignee.isEmpty ? "미확인" : item.assignee)
                            LabeledContent("기한", value: item.due.isEmpty ? "미확인" : item.due)
                        }
                        let references = item.references.compactMap { ordinals[$0]?.formatted() }
                        if !references.isEmpty {
                            Label("근거 문단 \(references.joined(separator: ", "))", systemImage: "text.quote")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

private func historyDate(_ date: Date) -> String {
    date.formatted(.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3)))
}
