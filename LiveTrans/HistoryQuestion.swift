import Foundation

enum HistoryQuestion {
    struct Reference: Identifiable, Equatable, Sendable {
        let entry: MeetingHistoryEntry
        let passage: MeetingQuestion.Passage

        // 같은 세션을 여러 번 저장하면 사본 간 문단 UUID가 같다.
        var id: String { "\(entry.id.uuidString)/\(passage.blockID.uuidString)" }
    }

    struct Request: Equatable, Sendable {
        let id: UUID
        let selectedIDs: Set<UUID>
        let input: MeetingQuestion.Input
        let references: [Reference]

        fileprivate init(id: UUID, selectedIDs: Set<UUID>, question: String, references: [Reference]) {
            self.id = id
            self.selectedIDs = selectedIDs
            self.references = references
            self.input = MeetingQuestion.Input(sessionID: id, question: question, passages: references.map(\.passage))
        }
    }

    struct Answer: Equatable, Sendable {
        let text: String
        let citations: [Reference]
    }

    enum RequestError: LocalizedError {
        case selectionChanged

        var errorDescription: String? {
            "선택한 사본 중 열 수 없는 기록이 있습니다. 목록을 확인하고 다시 선택해 주세요."
        }
    }

    private static func freshTranslation(of paragraph: MeetingHistorySnapshot.Paragraph,
                                         target: Locale.Language) -> String? {
        switch paragraph.status {
        case .original, .translating, .failed: return nil
        case .draft, .refined, .retranslated:
            guard paragraph.retranslation == .idle, !paragraph.isTranslationOutdated,
                  Locale.Language(identifier: paragraph.language).languageCode != target.languageCode,
                  let text = paragraph.translation, text.contains(where: { !$0.isWhitespace }) else { return nil }
            return text
        }
    }

    static func prepare(_ question: String, selected: Set<UUID>, store: MeetingHistoryStore,
                        requestID: UUID) async throws -> Request? {
        try Task.checkCancellation()
        guard !selected.isEmpty, question.contains(where: { !$0.isWhitespace }) else { return nil }
        // 저장 시각, 사본 ID 순서다. 선택한 사본이 지워졌다면 범위를 몰래 줄여서 질문하지 않는다.
        let meetings = try await store.loadSelected(selected)
        try Task.checkCancellation()
        guard meetings.count == selected.count else { throw RequestError.selectionChanged }
        let candidates = meetings.lazy.flatMap { meeting in
            let target = Locale.Language(identifier: meeting.snapshot.targetLanguage)
            return meeting.snapshot.paragraphs.enumerated().lazy.map { index, paragraph in
                MeetingQuestion.Candidate(origin: meeting.entry, blockID: paragraph.id, number: index + 1,
                                          source: paragraph.effectiveSource,
                                          translation: freshTranslation(of: paragraph, target: target))
            }
        }
        let best = MeetingQuestion.shortlist(question, candidates: candidates, groupBy: \.id)
        try Task.checkCancellation()
        guard !best.isEmpty else { return nil }

        // 순위에서 살아남은 사본에만 임시 번호를 붙인다. 사본 ID와 제목은 로컬 인용에만 남는다.
        var meetingNumber = 0
        var previous: UUID?
        let references = best.enumerated().map { offset, candidate in
            if previous != candidate.origin.id {
                meetingNumber += 1
                previous = candidate.origin.id
            }
            return Reference(entry: candidate.origin, passage: candidate.passage(alias: offset + 1, meeting: meetingNumber))
        }
        return Request(id: requestID, selectedIDs: selected, question: question, references: references)
    }

    static func isCurrent(_ request: Request, store: MeetingHistoryStore) async throws -> Bool {
        try await prepare(request.input.question, selected: request.selectedIDs, store: store, requestID: request.id) == request
    }

    static func matches(_ reference: Reference, in meeting: SavedMeeting) -> Bool {
        let passage = reference.passage
        guard meeting.entry.id == reference.entry.id, passage.number > 0,
              meeting.snapshot.paragraphs.indices.contains(passage.number - 1) else { return false }
        let paragraph = meeting.snapshot.paragraphs[passage.number - 1]
        let target = Locale.Language(identifier: meeting.snapshot.targetLanguage)
        return passage == MeetingQuestion.Passage(id: passage.id, blockID: paragraph.id, number: passage.number,
                                                   source: paragraph.effectiveSource,
                                                   translation: freshTranslation(of: paragraph, target: target),
                                                   meeting: passage.meeting)
    }

    static func respond(to request: Request, settings: RefineSettings) async throws -> Answer? {
        guard let answer = try await MeetingQuestion.respond(to: request.input, settings: settings) else { return nil }
        try Task.checkCancellation()
        let citations = try answer.citations.map { citation in
            guard let reference = request.references.first(where: { $0.passage.id == citation.id }),
                  request.selectedIDs.contains(reference.entry.id) else { throw MeetingQuestion.QuestionError.invalidResponse }
            return reference
        }
        return Answer(text: answer.text, citations: citations)
    }
}
