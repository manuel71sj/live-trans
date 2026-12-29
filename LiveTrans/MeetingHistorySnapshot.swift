import AVFoundation
import Foundation

struct MeetingHistorySnapshot: Codable, Sendable {
    enum TranslationStatus: String, Codable, Sendable {
        case original, translating, draft, refined, retranslated, failed

        var label: String {
            switch self {
            case .original: "원문과 같은 언어"
            case .translating: "번역 진행 중"
            case .draft: "1차 번역"
            case .refined: "보정 번역"
            case .retranslated: "수동 재번역"
            case .failed: "번역 실패"
            }
        }

        init(_ stage: SessionModel.Block.Stage) {
            self = switch stage {
            case .original: .original
            case .translating: .translating
            case .draft: .draft
            case .refined: .refined
            case .retranslated: .retranslated
            case .failed: .failed
            }
        }
    }

    enum RetranslationStatus: String, Codable, Sendable {
        case idle, running, failed

        var label: String? {
            switch self {
            case .idle: nil
            case .running: "재번역 진행 중"
            case .failed: "재번역 실패"
            }
        }

        init(_ status: SessionModel.Block.Retranslation) {
            self = switch status {
            case .idle: .idle
            case .running: .running
            case .failed: .failed
            }
        }
    }

    struct Paragraph: Identifiable, Codable, Sendable {
        let id: UUID
        let language: String
        let startSeconds: Double?
        let endSeconds: Double?
        let source: String
        let corrected: String?
        private(set) var edited: String?
        let draft: String?
        let refined: String?
        let retranslated: String?
        let translatedSource: String?
        let status: TranslationStatus
        let retranslation: RetranslationStatus
        let channel: MeetingInputChannel?
        fileprivate(set) var speakerName: String?

        // 이전 형식에는 이 표시가 없다. 보관본 수정 전의 번역은 그대로 두되 최신 번역으로 사용하지 않는다.
        private var archivedTranslationOutdated: Bool?

        var effectiveSource: String { edited ?? corrected ?? source }

        var translation: String? {
            if status == .original { return effectiveSource }
            return retranslated ?? refined ?? draft
        }

        var isTranslationOutdated: Bool {
            // 번역 최신성은 기존 색인과 같은 문자 비교를 쓴다. 수정·전송 충돌 비교는 별도다.
            translatedSource.map { $0 != effectiveSource } ?? (archivedTranslationOutdated == true)
        }

        fileprivate mutating func amend(_ text: String) {
            if status != .original, translatedSource == nil, translation != nil { archivedTranslationOutdated = true }
            edited = text
        }

        init(_ block: SessionModel.Block) {
            id = block.id
            language = block.language.minimalIdentifier
            let start = block.range.start.seconds
            let end = block.range.end.seconds
            startSeconds = start.isFinite ? start : nil
            endSeconds = end.isFinite ? end : nil
            source = block.source
            corrected = block.corrected
            edited = block.edited
            draft = block.draft
            refined = block.refined
            retranslated = block.retranslated
            translatedSource = block.translatedSource
            status = TranslationStatus(block.stage)
            retranslation = RetranslationStatus(block.retranslation)
            channel = block.channel
            speakerName = block.speakerName
        }
    }

    let sessionID: UUID
    let targetLanguage: String
    private(set) var paragraphs: [Paragraph]
    let notes: String
    let summary: MeetingDraft?
    private(set) var minutes: MeetingDraft?

    enum AmendmentLocation {
        case paragraph(Int), minutes(Int)
    }

    func locate(_ target: MeetingHistoryAmendment.Target) throws -> (location: AmendmentLocation, text: String) {
        switch target {
        case .paragraph(let id):
            if let index = paragraphs.firstIndex(where: { $0.id == id }) {
                return (.paragraph(index), paragraphs[index].effectiveSource)
            }
        case .minutes(let id):
            if let minutes, let index = minutes.items.firstIndex(where: { $0.id == id }) {
                return (.minutes(index), minutes.items[index].text)
            }
        }
        throw MeetingHistoryAmendment.AmendmentError.missingTarget
    }

    mutating func setSpeakerName(_ name: String?, paragraph id: UUID, expected: String?) throws {
        guard let index = paragraphs.firstIndex(where: { $0.id == id }) else { throw SpeakerNameError.missingParagraph }
        guard paragraphs[index].speakerName == expected else { throw SpeakerNameError.changed }
        paragraphs[index].speakerName = name
    }

    enum SpeakerNameError: LocalizedError {
        case missingParagraph, changed

        var errorDescription: String? {
            switch self {
            case .missingParagraph: "화자명을 바꿀 문단을 찾을 수 없습니다."
            case .changed: "다른 화면에서 화자명이 바뀌었습니다. 이 창을 닫고 최신 이름에서 다시 편집해 주세요."
            }
        }
    }

    mutating func apply(_ proposal: MeetingHistoryAmendment.Proposal) throws -> AmendmentLocation {
        let (location, currentText) = try locate(proposal.base.target)
        try proposal.validate(currentText: currentText)
        switch location {
        case .paragraph(let index): paragraphs[index].amend(proposal.text)
        case .minutes(let index): minutes?.items[index].text = proposal.text
        }
        return location
    }

    init(snapshot: SessionModel.Snapshot, drafts: [MeetingDraft.Kind: MeetingDraft]) {
        sessionID = snapshot.id
        targetLanguage = snapshot.targetLanguage.minimalIdentifier
        paragraphs = snapshot.blocks.map(Paragraph.init)
        notes = snapshot.notes
        summary = drafts[.summary]
        minutes = drafts[.minutes]
    }
}
