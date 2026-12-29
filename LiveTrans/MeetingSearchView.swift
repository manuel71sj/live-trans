import SwiftUI

struct MeetingSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var showsQuestion = false
    @State private var showsHistory = false
    @State private var questionDestination: UUID?
    let model: SessionModel
    let openParagraph: (UUID) -> Void

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hits = term.isEmpty ? [] : model.blocks.compactMap { Hit(block: $0, matching: term) }
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    TextField("원문·번역 검색", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .focused($searchFocused)
                    Button("회의 이력") { showsHistory = true }
                        .buttonStyle(.bordered)
                        .fixedSize()
                }
                .padding()
                .background(Palette.background)
                Palette.rule.frame(height: 1)
                Group {
                    if model.blocks.isEmpty {
                        ContentUnavailableView("현재 회의에 검색할 문단이 없습니다", systemImage: "text.page")
                    } else if term.isEmpty {
                        ContentUnavailableView("검색어를 입력하세요", systemImage: "magnifyingglass")
                    } else if hits.isEmpty {
                        ContentUnavailableView("일치하는 문단이 없습니다", systemImage: "magnifyingglass")
                    } else {
                        List(hits) { hit in
                            Button {
                                openParagraph(hit.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(hit.matches) { match in
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(match.id).font(Typography.meta).foregroundStyle(Palette.mutedForeground)
                                            Text(match.preview).foregroundStyle(Palette.foreground).multilineTextAlignment(.leading)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Palette.surface)
                            .accessibilityHint("본창에서 이 문단 열기")
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.surface)
            }
            .tint(Palette.primary)
            .navigationTitle("현재 회의 검색")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("회의에 질문") { showsQuestion = true }
                        .disabled(model.sessionID == nil)
                }
            }
        }
        #if os(macOS)
        .onAppear { searchFocused = true }
        #endif
        .sheet(isPresented: $showsQuestion, onDismiss: {
            guard let destination = questionDestination else { return }
            questionDestination = nil
            openParagraph(destination)
        }) {
            MeetingQuestionView(model: model) { id in
                questionDestination = id
                showsQuestion = false
            }
        }
        .sheet(isPresented: $showsHistory) { MeetingHistoryView(model: model) }
        #if os(macOS)
        .frame(width: 480, height: 400)
        #endif
    }

    private struct Hit: Identifiable {
        struct Match: Identifiable {
            let id: String
            let preview: AttributedString
        }

        let id: UUID
        let matches: [Match]

        init?(block: SessionModel.Block, matching term: String) {
            var matches: [Match] = []
            func append(_ text: String, label: String) {
                guard let range = text.range(of: term, options: [.caseInsensitive, .widthInsensitive]) else { return }
                let contextBefore = text[..<range.lowerBound].suffix(30)
                let contextAfter = text[range.upperBound...].prefix(50)
                var preview = AttributedString((contextBefore.startIndex == text.startIndex ? "" : "…") + contextBefore)
                var match = AttributedString(text[range])
                match.inlinePresentationIntent = .stronglyEmphasized
                preview.append(match)
                preview.append(AttributedString(contextAfter + (contextAfter.endIndex == text.endIndex ? "" : "…")))
                matches.append(Match(id: label, preview: preview))
            }
            append(block.source, label: block.stage == .original && block.edited == nil ? "원문·번역" : "원문")
            if let corrected = block.corrected, corrected != block.source { append(corrected, label: "교정본") }
            if let edited = block.edited { append(edited, label: block.stage == .original ? "편집본·번역" : "편집본") }
            if block.stage != .original, let translation = block.translation {
                append(translation, label: block.isTranslationOutdated ? "편집 전 번역" : "번역")
            }
            guard !matches.isEmpty else { return nil }
            id = block.id
            self.matches = matches
        }
    }
}
