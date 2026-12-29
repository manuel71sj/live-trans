import CoreMedia
import Foundation

nonisolated enum MeetingRetranscription {
    struct Change: Identifiable, Sendable {
        let id: UUID
        let proposal: MeetingHistoryAmendment.Proposal
        let startSeconds: Double
        let endSeconds: Double

        fileprivate init(paragraph: MeetingHistorySnapshot.Paragraph, entry: MeetingHistoryEntry, text: String,
                         startSeconds: Double, endSeconds: Double) {
            id = paragraph.id
            let base = MeetingHistoryAmendment.Source(entry: entry, target: .paragraph(paragraph.id),
                                                      text: paragraph.effectiveSource)
            proposal = .init(base: base, text: text)
            self.startSeconds = startSeconds
            self.endSeconds = endSeconds
        }
    }

    struct Unmatched: Identifiable, Sendable {
        let id: Int
        let text: String
        let startSeconds: Double
        let endSeconds: Double
    }

    struct Draft: Sendable {
        let entryID: UUID
        let sessionID: UUID
        let changes: [Change]
        let unmatched: [Unmatched]
    }

    enum RevisionError: LocalizedError {
        case missingAudio, emptySelection

        var errorDescription: String? {
            switch self {
            case .missingAudio: "이 회의에 보관된 오디오 파일을 찾을 수 없습니다."
            case .emptySelection: "반영할 전사 문단을 선택해 주세요."
            }
        }
    }

    private struct ArchivedRange {
        let paragraphIndex: Int
        let start: Double
        let end: Double
        let isSelectedLanguage: Bool
    }

    static func compare(meeting: SavedMeeting, passages: [SessionModel.ImportedParagraph], locale: Locale) -> Draft {
        let paragraphs = meeting.snapshot.paragraphs
        let language = locale.language.languageCode
        var ranges: [ArchivedRange] = []
        for (index, paragraph) in paragraphs.enumerated() {
            guard let start = paragraph.startSeconds, let end = paragraph.endSeconds, validRange(start, end) else { continue }
            let matches = language != nil && Locale.Language(identifier: paragraph.language).languageCode == language
            ranges.append(ArchivedRange(paragraphIndex: index, start: start, end: end, isSelectedLanguage: matches))
        }
        ranges.sort { $0.start < $1.start }

        var speech: [Unmatched] = []
        for (index, passage) in passages.enumerated() {
            let start = passage.range.start.seconds
            let end = passage.range.end.seconds
            guard validRange(start, end), passage.text.contains(where: { !$0.isWhitespace }) else { continue }
            speech.append(Unmatched(id: index, text: passage.text, startSeconds: start, endSeconds: end))
        }
        speech.sort { $0.startSeconds < $1.startSeconds }

        var first = ranges.startIndex
        var snippets: [Int: [Unmatched]] = [:]
        var incomplete: Set<Int> = []
        var unmatched: [Unmatched] = []
        for passage in speech {
            let start = passage.startSeconds, end = passage.endSeconds
            while first < ranges.endIndex, ranges[first].end <= start { first += 1 }

            var match: ArchivedRange?
            var ambiguous = false
            for range in ranges[first...] {
                guard range.start < end else { break }
                guard range.end > start else { continue }
                if let match {
                    if !ambiguous { incomplete.insert(match.paragraphIndex) }
                    incomplete.insert(range.paragraphIndex)
                    ambiguous = true
                } else {
                    match = range
                }
            }
            if let match, !ambiguous, match.isSelectedLanguage,
               min(end, match.end) - max(start, match.start) > (end - start) / 2 {
                snippets[match.paragraphIndex, default: []].append(passage)
            } else {
                if let match { incomplete.insert(match.paragraphIndex) }
                unmatched.append(passage)
            }
        }

        var changes: [Change] = []
        for range in ranges {
            guard let parts = snippets[range.paragraphIndex] else { continue }
            if incomplete.contains(range.paragraphIndex) || !coversParagraph(range, with: parts) {
                // 경계 발화가 누락되거나 일부 구간만 인식되면 문단 전체를 덮지 않는다.
                unmatched.append(contentsOf: parts)
                continue
            }
            let paragraph = paragraphs[range.paragraphIndex]
            let text = parts.lazy.map(\.text).joined(separator: " ")
            guard !paragraph.effectiveSource.utf8.elementsEqual(text.utf8) else { continue }
            changes.append(Change(paragraph: paragraph, entry: meeting.entry, text: text,
                                  startSeconds: range.start, endSeconds: range.end))
        }
        unmatched.sort { $0.startSeconds == $1.startSeconds ? $0.id < $1.id : $0.startSeconds < $1.startSeconds }
        return Draft(entryID: meeting.entry.id, sessionID: meeting.snapshot.sessionID, changes: changes, unmatched: unmatched)
    }

    private static func coversParagraph(_ range: ArchivedRange, with parts: [Unmatched]) -> Bool {
        // 두 전사기의 경계 오차는 허용하지만, 중복 범위로 빈 구간을 상쇄하지 않는다.
        let boundaryTolerance = 0.5
        guard let first = parts.first, abs(first.startSeconds - range.start) <= boundaryTolerance else { return false }
        var covered = 0.0
        var through = range.start
        var lastEnd = first.endSeconds
        for part in parts {
            lastEnd = max(lastEnd, part.endSeconds)
            let start = max(part.startSeconds, through)
            let end = min(part.endSeconds, range.end)
            if end > start {
                covered += end - start
                through = end
            }
        }
        return abs(lastEnd - range.end) <= boundaryTolerance && covered >= (range.end - range.start) * 0.9
    }

    private static func validRange(_ start: Double, _ end: Double) -> Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start
    }
}
