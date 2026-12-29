import Foundation

enum MeetingHistoryAmendment {
    enum Target: Equatable, Sendable {
        case paragraph(UUID), minutes(UUID)

        var label: String {
            switch self {
            case .paragraph: "전사 문단"
            case .minutes: "회의록 항목"
            }
        }
    }

    struct Source: Equatable, Sendable {
        let entry: MeetingHistoryEntry
        let target: Target
        let text: String

        func matchesText(_ other: String) -> Bool { text.utf8.elementsEqual(other.utf8) }

        static func == (lhs: Source, rhs: Source) -> Bool {
            lhs.entry == rhs.entry && lhs.target == rhs.target && lhs.matchesText(rhs.text)
        }
    }

    struct Proposal: Equatable, Sendable {
        let base: Source
        let text: String

        func validate(currentText: String) throws {
            guard base.matchesText(currentText) else { throw AmendmentError.stale(currentText) }
            guard text.contains(where: { !$0.isWhitespace }), !text.utf8.elementsEqual(currentText.utf8) else {
                throw AmendmentError.emptyOrUnchanged
            }
        }
    }

    enum AmendmentError: LocalizedError {
        case missingTarget, stale(String), emptyOrUnchanged

        var errorDescription: String? {
            switch self {
            case .missingTarget: "수정할 문단이나 회의록 항목을 찾을 수 없습니다."
            case .stale: "확인하는 동안 내용이 변경되었습니다. 최신 내용을 확인한 뒤 다시 수정해 주세요."
            case .emptyOrUnchanged: "기존 내용과 다른 텍스트를 입력해 주세요."
            }
        }
    }
}
