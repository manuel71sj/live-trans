import Darwin
import Foundation

enum MeetingMarkdownExport {
    enum Part: String, CaseIterable, Identifiable {
        case transcript, summary, minutes

        var id: Self { self }
        var title: String {
            switch self {
            case .transcript: "원문·번역"
            case .summary: "요약"
            case .minutes: "회의록"
            }
        }
    }

    static func data(snapshot: SessionModel.Snapshot, drafts: [MeetingDraft.Kind: MeetingDraft], selected: Set<Part>) -> Data {
        var markdown = "# 회의 기록\n"
        // 근거 문단 번호는 원문·번역을 제외해도 현재 회의에서 본 번호를 유지한다.
        let paragraphs: [UUID: Int] = selected.contains(.summary) || selected.contains(.minutes)
            ? Dictionary(uniqueKeysWithValues: snapshot.blocks.enumerated().map { ($1.id, $0 + 1) }) : [:]
        for part in Part.allCases where selected.contains(part) {
            switch part {
            case .transcript:
                guard !snapshot.blocks.isEmpty else { continue }
                markdown += "\n## \(part.title)\n"
                for (offset, block) in snapshot.blocks.enumerated() {
                    markdown += "\n### 문단 \(offset + 1)\n\n"
                    if let status = status(for: block) {
                        markdown += "**번역 상태**: \(status)\n"
                    } else if let translation = block.translation {
                        markdown += "**원문**\n\n\(quote(block.effectiveSource))\n\n**번역**\n\n\(quote(translation))\n"
                    }
                }
            case .summary, .minutes:
                let kind: MeetingDraft.Kind = part == .summary ? .summary : .minutes
                guard let draft = drafts[kind], !draft.items.isEmpty else { continue }
                let itemsBySection = Dictionary(grouping: draft.items, by: \.section)
                markdown += "\n## \(part.title)\n"
                for section in kind.sections {
                    guard let items = itemsBySection[section], !items.isEmpty else { continue }
                    if kind == .minutes { markdown += "\n### \(section.label)\n" }
                    for item in items {
                        markdown += "\n\(quote(item.text))\n"
                        if section == .actions {
                            markdown += "\n**담당자**: \(escape(orUnknown(item.assignee)))  \n**기한**: \(escape(orUnknown(item.due)))\n"
                        }
                        let references = item.references.compactMap { paragraphs[$0] }.map { "문단 \($0)" }
                        if !references.isEmpty { markdown += "\n**근거**: \(references.joined(separator: ", "))\n" }
                    }
                }
            }
        }
        return Data(markdown.utf8)
    }

    static func write(_ data: Data, to destination: URL) throws {
        try data.write(to: destination, options: .atomic)
    }

    /// 완성된 파일만 공개하고, 목적지 이름이 먼저 생겼다면 대체하지 않는다.
    static func writeNew(_ data: Data, to destination: URL) throws -> Bool {
        var temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".livetrans-export-XXXXXX").path.utf8CString
        return try temporary.withUnsafeMutableBufferPointer { buffer in
            // utf8CString은 항상 널 종료 문자를 포함한다.
            let source = buffer.baseAddress!
            let descriptor = mkstemp(source)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            var moved = false
            defer { if !moved { _ = unlink(source) } }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
            let status = destination.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return EINVAL }
                return renamex_np(source, path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
            if status == EEXIST { return false }
            guard status == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(status)) }
            moved = true
            return true
        }
    }

    private static func status(for block: SessionModel.Block) -> String? {
        switch block.retranslation {
        case .running: return "재번역 진행 중"
        case .failed: return "재번역 실패"
        case .idle: break
        }
        switch block.stage {
        case .translating: return "번역 진행 중"
        case .failed: return "번역 실패"
        default: return block.isTranslationOutdated ? "전사 변경 후 재번역 필요" : nil
        }
    }

    private static func orUnknown(_ value: String) -> String { value.isEmpty ? "미확인" : value }

    private static func quote(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> \(escape($0))" }.joined(separator: "  \n")
    }

    private static let markdownPunctuation: Set<Character> = ["\\", "`", "*", "_", "{", "}", "[", "]", "<", ">", "(", ")", "#", "+", "-", ".", "!", "|", "~", "&", "="]

    private static func escape(_ text: some StringProtocol) -> String {
        var escaped = ""
        escaped.reserveCapacity(text.utf8.count)
        for character in text {
            if markdownPunctuation.contains(character) { escaped.append("\\") }
            if !character.isNewline { escaped.append(character) }
            else { escaped.append(" ") }
        }
        return escaped
    }
}
