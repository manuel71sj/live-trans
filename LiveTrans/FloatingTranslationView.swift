#if os(macOS)
import SwiftUI

/// 포커스와 관계없이 플로팅 창을 연 본창을 찾는다.
struct FloatingWindowAnchor: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct FloatingTranslationView: View {
    let model: SessionModel
    let openParagraph: (UUID) -> Void

    var body: some View {
        let recent = Array(model.blocks.reversed().lazy.filter { $0.translation != nil }.prefix(3))
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Label(inputStatus, systemImage: model.isRunning ? "waveform" : "pause.circle")
                    .font(.headline)
                if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
                if model.isFinalizingTranslations { Text("번역·후보정 마무리 중…").foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if recent.isEmpty {
                        Text("아직 표시할 번역이 없습니다.").foregroundStyle(.secondary)
                    }
                    ForEach(recent) { block in
                        if let translation = block.translation {
                            Button {
                                openParagraph(block.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(translation, systemImage: "arrow.up.forward.app")
                                        .multilineTextAlignment(.leading)
                                    if block.isTranslationOutdated {
                                        Text("편집 전 전사를 번역한 결과입니다.").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("본창에서 이 문단 열기")
                            .accessibilityHint("본창에서 이 문단 열기")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        }
    }

    private var inputStatus: String {
        if model.isRunning {
            if model.isWaitingForAppAudio { return "앱 재생 대기 중" }
            if let app = model.runningApp { return "듣는 중 · \(app.name)" }
            return "듣는 중 · 마이크"
        }
        return model.sessionID == nil ? "입력 대기 중" : "입력 중지됨"
    }
}
#endif
