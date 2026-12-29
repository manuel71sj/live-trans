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
        let edited: String?
        let draft: String?
        let refined: String?
        let retranslated: String?
        let translatedSource: String?
        let status: TranslationStatus
        let retranslation: RetranslationStatus

        var translation: String? {
            if status == .original { return edited ?? corrected ?? source }
            return retranslated ?? refined ?? draft
        }

        var isTranslationOutdated: Bool {
            translatedSource.map { $0 != (edited ?? corrected ?? source) } ?? false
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
        }
    }

    let sessionID: UUID
    let targetLanguage: String
    let paragraphs: [Paragraph]
    let notes: String
    let summary: MeetingDraft?
    let minutes: MeetingDraft?

    init(snapshot: SessionModel.Snapshot, drafts: [MeetingDraft.Kind: MeetingDraft]) {
        sessionID = snapshot.id
        targetLanguage = snapshot.targetLanguage.minimalIdentifier
        paragraphs = snapshot.blocks.map(Paragraph.init)
        notes = snapshot.notes
        summary = drafts[.summary]
        minutes = drafts[.minutes]
    }
}
