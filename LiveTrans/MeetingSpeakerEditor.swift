import SwiftUI

struct MeetingSpeakerAttribution: View {
    let channel: MeetingInputChannel?
    let name: String?

    var body: some View {
        if channel != nil || name != nil {
            HStack(alignment: .center, spacing: 6) {
                if let channel {
                    Text("출처: \(channel.label)")
                        .editorialTag(foreground: Palette.mutedForeground)
                }
                if let name {
                    Text(verbatim: "화자: \(name)")
                        .lineLimit(2)
                        .editorialTag(foreground: Palette.foreground)
                }
            }
        }
    }
}

struct MeetingSpeakerEditor: View {
    let channel: MeetingInputChannel?
    let originalName: String?
    let onSave: (String?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var text: String
    @State private var saving = false
    @State private var conflict = false
    @State private var failure: String?

    init(channel: MeetingInputChannel?, name: String?, onSave: @escaping (String?) async throws -> Void) {
        self.channel = channel
        originalName = name
        self.onSave = onSave
        _text = State(initialValue: name ?? "")
    }

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? nil : trimmed
        NavigationStack {
            Form {
                if let channel { LabeledContent("출처", value: channel.label) }
                TextField("화자명", text: $text)
                    .focused($nameFocused)
                    .disabled(saving || conflict)
                    .onSubmit { if name != originalName { save(name) } }
                Text("이 문단의 이름만 바뀝니다. 원문, 번역, 시간은 유지됩니다.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
                if originalName != nil {
                    Button("화자명 지우기", role: .destructive) { save(nil) }
                        .disabled(saving || conflict)
                }
                if let failure {
                    Text(failure).font(.callout).foregroundStyle(Palette.onAir)
                }
            }
            .formStyle(.grouped)
            .editorialSheetChrome()
            .navigationTitle("화자명 편집")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") { save(name) }.disabled(saving || conflict || name == originalName)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .onAppear { nameFocused = true }
        .frame(width: 430, height: 250)
        #endif
    }

    private func save(_ name: String?) {
        guard !saving, !conflict else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await onSave(name)
                dismiss()
            } catch MeetingHistorySnapshot.SpeakerNameError.changed {
                conflict = true
                failure = MeetingHistorySnapshot.SpeakerNameError.changed.localizedDescription
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
