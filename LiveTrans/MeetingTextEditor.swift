import SwiftUI

struct MeetingTextEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editorFocused: Bool
    @State private var text: String
    let title: String
    let block: SessionModel.Block?
    let onSave: (String) -> Void
    let onRetranslate: ((String) -> Void)?

    init(title: String, text: String, block: SessionModel.Block? = nil, onSave: @escaping (String) -> Void,
         onRetranslate: ((String) -> Void)? = nil) {
        self.title = title
        _text = State(initialValue: text)
        self.block = block
        self.onSave = onSave
        self.onRetranslate = onRetranslate
    }

    var body: some View {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSave = block == nil || !cleaned.isEmpty
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if let block {
                    Text("최초 전사").font(Typography.meta).foregroundStyle(Palette.mutedForeground)
                    Text(block.source).foregroundStyle(Palette.foreground).lineLimit(3).textSelection(.enabled)
                }
                TextEditor(text: $text)
                    .accessibilityLabel(block == nil ? "회의 메모 입력" : "편집할 전사")
                    .focused($editorFocused)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.rule, lineWidth: 1) }
                if let block, block.stage != .original, let onRetranslate {
                    Button("저장하고 이 문단 다시 번역") {
                        onRetranslate(cleaned)
                        dismiss()
                    }
                    .disabled(!canSave || cleaned == block.translatedSource)
                }
            }
            .padding()
            .background(Palette.background)
            .tint(Palette.primary)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        onSave(text)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
        #if os(macOS)
        .onAppear { editorFocused = true }
        .frame(width: 490, height: 360)
        #endif
    }
}
