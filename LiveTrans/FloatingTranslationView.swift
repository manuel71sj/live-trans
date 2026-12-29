#if os(macOS)
import SwiftUI

/// 포커스와 관계없이 플로팅 창을 연 본창을 찾는다.
struct FloatingWindowAnchor: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct FloatingTranslationView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: SessionModel
    let openParagraph: (UUID) -> Void

    var body: some View {
        let recent = Array(model.blocks.reversed().lazy.filter { $0.translation != nil }.prefix(3))
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if model.isRunning {
                        Circle()
                            .fill(Palette.onAir)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "pause.circle")
                            .foregroundStyle(Palette.mutedForeground)
                            .accessibilityHidden(true)
                    }
                    Text(inputStatus)
                        .font(Typography.label)
                        .foregroundStyle(Palette.foreground)
                    Spacer(minLength: 8)
                    Text("최근 \(recent.count)개")
                        .font(Typography.meta)
                        .foregroundStyle(Palette.mutedForeground)
                }
                if !model.status.isEmpty {
                    Text(model.status)
                        .font(Typography.caption)
                        .foregroundStyle(Palette.mutedForeground)
                }
                if model.isFinalizingTranslations {
                    Text("번역·후보정 마무리 중…")
                        .font(Typography.caption)
                        .foregroundStyle(Palette.mutedForeground)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Palette.background)
            Palette.rule.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if recent.isEmpty {
                        Text("아직 표시할 번역이 없습니다.")
                            .font(Typography.label)
                            .foregroundStyle(Palette.mutedForeground)
                    }
                    ForEach(Array(recent.enumerated()), id: \.element.id) { index, block in
                        if let translation = block.translation {
                            let isLatest = index == 0
                            Button {
                                openParagraph(block.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(translation)
                                            .font(isLatest ? Typography.readingLead : Typography.readingSecondary)
                                            .foregroundStyle(isLatest ? Palette.foreground : Palette.mutedForeground)
                                            .lineSpacing(isLatest ? 3 : 2)
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "arrow.up.forward.app")
                                            .font(Typography.caption)
                                            .foregroundStyle(isLatest ? Palette.primary : Palette.mutedForeground)
                                            .accessibilityHidden(true)
                                    }
                                    if block.isTranslationOutdated {
                                        Text("편집 전 전사를 번역한 결과입니다.")
                                            .font(Typography.caption)
                                            .foregroundStyle(Palette.draft)
                                    }
                                }
                                .padding(.horizontal, isLatest ? 12 : 4)
                                .padding(.top, 10)
                                .padding(.bottom, isLatest ? 10 : 2)
                                .background {
                                    if isLatest {
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(Palette.surfaceElevated)
                                    }
                                }
                                .overlay {
                                    if isLatest {
                                        RoundedRectangle(cornerRadius: 6)
                                            .strokeBorder(Palette.primary.opacity(0.32), lineWidth: 1)
                                    }
                                }
                                .overlay(alignment: .top) {
                                    if !isLatest {
                                        Palette.rule.frame(height: 1)
                                    }
                                }
                                .opacity(index == 2 ? 0.8 : 1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(EditorialPressButtonStyle())
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -4)))
                            .help("본창에서 이 문단 열기")
                            .accessibilityHint("본창에서 이 문단 열기")
                        }
                    }
                }
                .animation(reduceMotion ? Motion.gentle(0.15) : Motion.snappy(0.22), value: recent.first?.id)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .background(Palette.surface)
        }
        .tint(Palette.primary)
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
