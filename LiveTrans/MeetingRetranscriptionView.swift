import Speech
import SwiftUI

struct MeetingRetranscriptionView: View {
    let meeting: SavedMeeting
    let onApply: (SavedMeeting) -> Void

    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var locales: [Locale]?
    @State private var sourceLocale: Locale?
    @State private var draft: MeetingRetranscription.Draft?
    @State private var selected: Set<UUID> = []
    @State private var work: Work?
    @State private var message: String?

    private let archivedLanguage: Locale.Language?
    private let hasMixedLanguages: Bool
    private static let displayLocale = Locale(identifier: "ko")
    private static let missingAudioMessage = "녹음이 삭제되었거나 삭제 중입니다. 저장된 문단은 변경되지 않았습니다."

    init(meeting: SavedMeeting, onApply: @escaping (SavedMeeting) -> Void) {
        self.meeting = meeting
        self.onApply = onApply
        let languages = meeting.snapshot.paragraphs.lazy.map { Locale.Language(identifier: $0.language) }
        let first = languages.first { $0.languageCode != nil }
        archivedLanguage = first
        hasMixedLanguages = first.map { source in
            languages.contains { $0.languageCode != nil && $0.languageCode != source.languageCode }
        } ?? false
    }

    private var isRecordingUnavailable: Bool {
        MeetingRecordingPlayback.shared.isUnavailable(meeting.snapshot.sessionID)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("보관 사본", value: meeting.entry.title)
                    Text("이 기기에 보관된 녹음을 한 언어로 다시 전사합니다. 채택한 문단만 이 사본에서 수정되며, 최초 전사와 시간은 유지됩니다. 다른 언어의 기존 번역은 전사 변경 전 번역으로 표시됩니다.")
                        .font(.callout)
                        .foregroundStyle(Palette.mutedForeground)
                    if hasMixedLanguages {
                        Text("이 보관 사본에는 여러 원문 언어가 있습니다. 이번 재전사에 사용할 언어를 하나 선택하세요.")
                            .font(.callout)
                            .foregroundStyle(Palette.mutedForeground)
                    }
                    if let locales {
                        if locales.isEmpty {
                            Text("이 기기에서 지원하는 전사 언어가 없습니다.")
                                .foregroundStyle(Palette.mutedForeground)
                        } else {
                            Picker("원문 언어", selection: $sourceLocale) {
                                Text("언어 선택").tag(Locale?.none)
                                ForEach(locales, id: \.identifier) { locale in
                                    Text(Self.displayLocale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                                        .tag(Optional(locale))
                                }
                            }
                            .disabled(work != nil || isRecordingUnavailable)
                        }
                    } else {
                        ProgressView("지원하는 전사 언어를 확인하는 중…")
                    }
                    if let operation = work?.operation {
                        ProgressView(operation.label)
                        if operation != .applying {
                            Button("취소", role: .cancel, action: cancelWork)
                        }
                    } else if let locales, !locales.isEmpty {
                        Button(draft == nil ? "재전사 시작" : "다시 재전사", action: startRetranscription)
                            .disabled(sourceLocale == nil || isRecordingUnavailable)
                    }
                    if isRecordingUnavailable {
                        Text(Self.missingAudioMessage).foregroundStyle(Palette.onAir)
                    } else if let message {
                        Text(message).foregroundStyle(Palette.mutedForeground)
                    }
                } header: {
                    editorialSectionHeader("재전사 설정")
                }
                if let draft, !isRecordingUnavailable {
                    review(draft)
                }
            }
            .formStyle(.grouped)
            .editorialSheetChrome()
            .navigationTitle("녹음 재전사")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { cancelWork(); dismiss() }
                        .disabled(work?.operation == .applying)
                }
            }
        }
        .interactiveDismissDisabled(work?.operation == .applying)
        .task { await loadLocales() }
        .onChange(of: sourceLocale) {
            discardDraft()
            message = nil
        }
        .onChange(of: isRecordingUnavailable) { _, unavailable in
            guard unavailable else { return }
            discardDraft()
            message = nil
            if work?.operation == .applying {
                work?.task.cancel()
            } else {
                cancelWork()
            }
        }
        .onDisappear { if work?.operation != .applying { cancelWork() } }
        #if os(macOS)
        .frame(width: 600, height: 550)
        #endif
    }

    @ViewBuilder
    private func review(_ draft: MeetingRetranscription.Draft) -> some View {
        if !draft.changes.isEmpty {
            Section {
                Text("현재 문구와 재전사 제안을 비교한 뒤 바꿀 문단만 선택하세요.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
                Button("선택한 문단 채택") { apply(draft) }
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.primary)
                    .disabled(selected.isEmpty || work != nil)
                Button("제안 거절", role: .cancel) { discardDraft(); dismiss() }
                    .disabled(work != nil)
            } header: {
                HStack(spacing: 8) {
                    Text("검토 및 채택")
                        .font(Typography.heading(size: 12))
                        .foregroundStyle(Palette.mutedForeground)
                    Text("재전사 초안")
                        .editorialStatusBadge(color: Palette.draft)
                }
            }
            Section {
                ForEach(draft.changes, id: \.id) { change in
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: selection(for: change.id)) {
                            Text("이 문단 선택 · \(timeRange(change.startSeconds, change.endSeconds))")
                                .font(.subheadline)
                        }
                        #if os(macOS)
                        .toggleStyle(.checkbox)
                        #endif
                        .disabled(work != nil)
                        comparisonLayout {
                            transcript("현재 문구", change.proposal.base.text)
                            transcript("재전사 제안", change.proposal.text)
                        }
                        .textSelection(.enabled)
                    }
                }
            } header: {
                editorialSectionHeader("변경 제안")
            }
        }
        if !draft.unmatched.isEmpty {
            Section {
                Text("기존 문단의 경계를 넘거나 일부만 다시 인식된 발화는 채택할 수 없습니다.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
                ForEach(draft.unmatched, id: \.id) { passage in
                    transcript(timeRange(passage.startSeconds, passage.endSeconds), passage.text)
                        .textSelection(.enabled)
                }
            } header: {
                editorialSectionHeader("연결되지 않은 발화 (참고용)")
            }
        }
    }

    private var comparisonLayout: AnyLayout {
        #if os(iOS)
        if horizontalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize {
            return AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        }
        #endif
        return AnyLayout(HStackLayout(alignment: .top, spacing: 16))
    }

    private func transcript(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Typography.meta).foregroundStyle(Palette.mutedForeground)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func timeRange(_ start: Double, _ end: Double) -> String {
        "\(Duration.seconds(start).formatted(.time(pattern: .minuteSecond))) – \(Duration.seconds(end).formatted(.time(pattern: .minuteSecond)))"
    }

    private func selection(for id: UUID) -> Binding<Bool> {
        Binding {
            selected.contains(id)
        } set: { isSelected in
            if isSelected { selected.insert(id) } else { selected.remove(id) }
        }
    }

    private func loadLocales() async {
        let supported = await SpeechTranscriber.supportedLocales
        guard !Task.isCancelled else { return }
        locales = supported
        if let archivedLanguage {
            sourceLocale = supported.first { $0.language.maximalIdentifier == archivedLanguage.maximalIdentifier }
                ?? supported.first { $0.language.languageCode == archivedLanguage.languageCode }
        }
    }

    private func startRetranscription() {
        guard let sourceLocale, work == nil else { return }
        discardDraft()
        run(.transcribing) {
            let url = try await availableAudioURL()
            let passages = try await MeetingAudioFile.retranscribeRetained(url, locale: sourceLocale)
            try Task.checkCancellation()
            let current = try await MeetingHistoryStore.local.load(meeting.entry.id)
            _ = try await availableAudioURL()
            let result = MeetingRetranscription.compare(meeting: current, passages: passages, locale: sourceLocale)
            draft = result
            if result.changes.isEmpty { message = "채택할 수 있는 기존 문단의 변경이 없습니다." }
        }
    }

    private func apply(_ draft: MeetingRetranscription.Draft) {
        let selection = selected
        guard !selection.isEmpty else { return }
        run(.applying) {
            guard !isRecordingUnavailable else { throw MeetingRetranscription.RevisionError.missingAudio }
            let updated = try await MeetingRecordingStore.local.applyRetranscription(draft, selected: selection)
            onApply(updated)
            dismiss()
        }
    }

    private func availableAudioURL() async throws -> URL {
        try Task.checkCancellation()
        guard !isRecordingUnavailable else { throw MeetingRetranscription.RevisionError.missingAudio }
        let url = try await MeetingRecordingStore.local.audioURL(id: meeting.snapshot.sessionID)
        try Task.checkCancellation()
        guard let url, !isRecordingUnavailable else { throw MeetingRetranscription.RevisionError.missingAudio }
        return url
    }

    private func run(_ operation: Operation, _ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        message = nil
        let id = UUID()
        let task = Task {
            defer { if work?.id == id { work = nil } }
            do {
                try await action()
            } catch MeetingRetranscription.RevisionError.missingAudio {
                guard !Task.isCancelled else { return }
                discardDraft()
                message = Self.missingAudioMessage
            } catch {
                guard !Task.isCancelled else { return }
                if operation == .transcribing {
                    message = "다시 전사하지 못했습니다. \(error.localizedDescription)"
                } else {
                    discardDraft()
                    message = "저장된 문단은 변경되지 않았습니다. 다시 재전사해 제안을 확인해 주세요. \(error.localizedDescription)"
                }
            }
        }
        work = Work(id: id, operation: operation, task: task)
    }

    private func discardDraft() {
        draft = nil
        selected.removeAll()
    }

    private func cancelWork() {
        work?.task.cancel()
        work = nil
    }

    private struct Work {
        let id: UUID
        let operation: Operation
        let task: Task<Void, Never>
    }

    private enum Operation: Equatable {
        case transcribing, applying

        var label: String {
            switch self {
            case .transcribing: "기기에서 녹음을 다시 전사하는 중…"
            case .applying: "선택한 문단을 저장하는 중…"
            }
        }
    }
}
