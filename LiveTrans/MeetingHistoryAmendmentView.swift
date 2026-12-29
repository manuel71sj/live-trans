import SwiftUI

struct MeetingHistoryAmendmentView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var source: MeetingHistoryAmendment.Source
    @State private var approval: Request?
    @State private var proposal: MeetingHistoryAmendment.Proposal?
    @State private var operation: Operation?
    @State private var task: Task<Void, Never>?
    @State private var message: String?

    let onApplied: (SavedMeeting) -> Void

    init(source: MeetingHistoryAmendment.Source, onApplied: @escaping (SavedMeeting) -> Void) {
        _source = State(initialValue: source)
        self.onApplied = onApplied
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("보관 사본", value: source.entry.title)
                    LabeledContent("항목", value: source.target.label)
                    Text("이 사본에만 적용됩니다. 현재 회의와 최초 전사는 바뀌지 않습니다.")
                        .font(.callout)
                        .foregroundStyle(Palette.mutedForeground)
                } header: {
                    editorialSectionHeader("수정 대상")
                }
                Section {
                    Text(verbatim: (approval?.source ?? source).text)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    editorialSectionHeader(approval == nil ? "현재 문구" : "이번 요청에서 전송할 문구")
                }
                if let approval { confirmation(approval) }
                if let proposal { comparison(proposal) }
                if let message { Text(message).foregroundStyle(Palette.mutedForeground) }
                Section {
                    if let operation {
                        ProgressView(operation.label)
                        if operation != .applying {
                            Button("요청 취소", role: .cancel) { cancel(); message = "요청을 취소했습니다." }
                        }
                    } else if approval == nil {
                        Button(proposal == nil ? "수정 제안 생성" : "다시 제안 생성", action: prepare)
                    }
                }
            }
            .formStyle(.grouped)
            .editorialSheetChrome()
            .navigationTitle("\(source.target.label) 수정 제안")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { cancel(); dismiss() }.disabled(operation == .applying)
                }
            }
        }
        .interactiveDismissDisabled(operation == .applying)
        .onDisappear { if operation != .applying { cancel() } }
        #if os(macOS)
        .frame(width: 590, height: 520)
        #endif
    }

    private func confirmation(_ request: Request) -> some View {
        Section {
            LabeledContent("제공자", value: request.settings.provider.label)
            LabeledContent("모델", value: request.settings.model.isEmpty ? "회의 모델 설정에서 선택하세요" : request.settings.model)
            if request.settings.provider == .local {
                LabeledContent("서버 주소", value: localServerURL(request.settings.baseURL)?.absoluteString ?? "올바른 주소를 설정하세요")
            }
            Text("위 문구와 수정할 항목 종류만 전송합니다. 회의 제목, 메모, 다른 문단·회의 및 오디오는 보내지 않습니다.")
                .font(.callout)
                .foregroundStyle(Palette.mutedForeground)
            Button("전송 및 제안 받기") {
                approval = nil
                run(.generating) { try await generate(request) }
            }
            .disabled(request.settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || (request.settings.provider == .local && localServerURL(request.settings.baseURL) == nil))
            Button("전송 취소", role: .cancel) { approval = nil }
        } header: {
            editorialSectionHeader("전송 대상 확인")
        }
    }

    private func comparison(_ proposal: MeetingHistoryAmendment.Proposal) -> some View {
        let isStale = !proposal.base.matchesText(source.text)
        return Section {
            if isStale {
                LabeledContent("제안의 기준 문구") { Text(verbatim: proposal.base.text) }
                Text("그사이 현재 문구가 바뀌었습니다. 위 차이를 확인하고 현재 내용으로 새 제안을 요청해 주세요.")
                    .font(.callout)
                    .foregroundStyle(Palette.draft)
            }
            Text(verbatim: proposal.text)
                .fixedSize(horizontal: false, vertical: true)
            Button("이 사본에 적용") { apply(proposal) }
                .buttonStyle(.borderedProminent)
                .tint(Palette.primary)
                .disabled(isStale || operation != nil || approval != nil)
            Button("제안 거절", role: .cancel) { self.proposal = nil; dismiss() }
                .disabled(operation != nil || approval != nil)
        } header: {
            HStack(spacing: 8) {
                Text("제안 문구")
                    .font(Typography.heading(size: 12))
                    .foregroundStyle(Palette.mutedForeground)
                Text("수정 제안")
                    .editorialStatusBadge(color: Palette.draft)
            }
        }
    }

    private func prepare() {
        run(.preparing) {
            let current = try await refreshSource()
            try Task.checkCancellation()
            guard current == source else {
                source = current
                message = "대상 문구가 바뀌었습니다. 현재 문구를 확인하고 다시 요청해 주세요."
                return
            }
            let request = Request(source: current, settings: .current(.meeting))
            if request.settings.provider == .onDevice {
                operation = .generating
                try await generate(request)
            } else {
                approval = request
            }
        }
    }

    private func generate(_ request: Request) async throws {
        let before = try await refreshSource()
        try Task.checkCancellation()
        guard before == request.source else {
            source = before
            message = "확인 뒤 문구가 바뀌었습니다. 현재 문구를 확인하고 다시 요청해 주세요."
            return
        }
        let candidate = try await MeetingHistoryAmendmentGenerator.generate(from: request.source, settings: request.settings)
        let current = try await refreshSource()
        try Task.checkCancellation()
        source = current
        proposal = candidate
        if candidate == nil { message = "모델이 제안할 변경을 찾지 못했습니다." }
    }

    private func apply(_ proposal: MeetingHistoryAmendment.Proposal) {
        run(.applying) {
            let updated = try await MeetingHistoryStore.local.applyAmendment(proposal)
            onApplied(updated)
            dismiss()
        }
    }

    private func refreshSource() async throws -> MeetingHistoryAmendment.Source {
        try await MeetingHistoryStore.local.amendmentSource(meetingID: source.entry.id, target: source.target)
    }

    private func run(_ next: Operation, _ work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        operation = next
        message = nil
        task = Task {
            defer {
                if !Task.isCancelled { operation = nil; task = nil }
            }
            do {
                try Task.checkCancellation()
                try await work()
            } catch is CancellationError {
                return
            } catch MeetingHistoryAmendment.AmendmentError.stale(let latest) {
                guard !Task.isCancelled else { return }
                source = .init(entry: source.entry, target: source.target, text: latest)
                message = MeetingHistoryAmendment.AmendmentError.stale(latest).localizedDescription
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        operation = nil
        approval = nil
    }

    private enum Operation: Equatable {
        case preparing, generating, applying

        var label: String {
            switch self {
            case .preparing: "보관 문구를 확인하는 중…"
            case .generating: "수정 제안을 만드는 중…"
            case .applying: "선택한 수정안을 적용하는 중…"
            }
        }
    }

    private struct Request {
        let source: MeetingHistoryAmendment.Source
        let settings: RefineSettings
    }
}
