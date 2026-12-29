import CryptoKit
import Foundation

nonisolated enum MeetingSubtitle {
    struct Cue: Hashable, Sendable {
        let startMilliseconds: Int64
        let endMilliseconds: Int64
        let text: String
    }

    struct File: Sendable {
        let title: String
        let cues: [Cue]
        let signature: SHA256.Digest
    }

    nonisolated static func parse(_ text: String, fileExtension: String) throws -> [Cue] {
        try parse(text, format: Format(fileExtension: fileExtension))
    }

    @concurrent
    static func read(_ url: URL) async throws -> File {
        try Task.checkCancellation()
        guard url.isFileURL else { throw ImportError.notLocalFile }
        let format = try Format(fileExtension: url.pathExtension)
        let cues = try parse(readText(url), format: format)
        return try File(
            title: url.deletingPathExtension().lastPathComponent,
            cues: cues,
            signature: signature(for: cues)
        )
    }

    private enum Format: String {
        case srt, vtt

        init(fileExtension: String) throws {
            guard let format = Self(rawValue: fileExtension.lowercased()) else {
                throw ImportError.unsupportedFormat
            }
            self = format
        }
    }

    private enum ImportError: LocalizedError {
        case notLocalFile
        case unsupportedFormat
        case unreadableFile(String)
        case invalidUTF8
        case invalidWebVTTHeader
        case misplacedWebVTTBlock(Int)
        case missingSRTIndex(Int)
        case invalidTiming(Int)
        case emptyText(Int)
        case duplicateCue(Int)
        case noCues

        var errorDescription: String? {
            switch self {
            case .notLocalFile: "기기에서 자막 파일을 선택해 주세요."
            case .unsupportedFormat: "SRT(.srt) 또는 WebVTT(.vtt) 파일을 선택해 주세요."
            case .unreadableFile(let reason): "자막 파일을 읽지 못했습니다. \(reason)"
            case .invalidUTF8: "자막 파일을 UTF-8로 저장한 뒤 다시 선택해 주세요."
            case .invalidWebVTTHeader: "WebVTT 첫 줄의 WEBVTT 표시와 헤더 뒤 빈 줄을 확인해 주세요."
            case .misplacedWebVTTBlock(let line): "\(line)줄: STYLE과 REGION 블록은 첫 자막 앞에 있어야 합니다."
            case .missingSRTIndex(let line): "\(line)줄: SRT 자막 번호가 올바르지 않습니다."
            case .invalidTiming(let line): "\(line)줄: 자막 시간 형식을 확인해 주세요. 종료 시간은 시작 시간보다 뒤여야 합니다."
            case .emptyText(let line): "\(line)줄: 시간은 있지만 자막 본문이 없습니다."
            case .duplicateCue(let line): "\(line)줄: 시작·종료 시간과 본문이 모두 같은 자막이 이미 있습니다."
            case .noCues: "가져올 자막이 없습니다."
            }
        }
    }

    private static func readText(_ url: URL) throws -> String {
        let data: Data
        do {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            data = try Data(contentsOf: url)
        } catch {
            throw ImportError.unreadableFile(error.localizedDescription)
        }
        try Task.checkCancellation()
        guard let text = String(data: data, encoding: .utf8) else { throw ImportError.invalidUTF8 }
        return text
    }

    private struct Lines {
        let source: String
        private var position: String.Index
        private(set) var number = 0

        init(_ source: String) {
            self.source = source
            let scalars = source.unicodeScalars
            position = scalars.first == "\u{FEFF}" ? scalars.index(after: scalars.startIndex) : source.startIndex
        }

        mutating func next() throws -> Substring? {
            try Task.checkCancellation()
            let bytes = source.utf8
            guard position != bytes.endIndex else { return nil }
            let end = bytes[position...].firstIndex { $0 == 10 || $0 == 13 } ?? bytes.endIndex
            let line = source[position..<end]
            position = end
            if position != bytes.endIndex {
                bytes.formIndex(after: &position)
                if bytes[end] == 13, position != bytes.endIndex, bytes[position] == 10 {
                    bytes.formIndex(after: &position)
                }
            }
            number += 1
            return line
        }

        mutating func skipBlock() throws {
            while let line = try next(), !line.isEmpty {}
        }
    }

    private static func parse(_ text: String, format: Format) throws -> [Cue] {
        var lines = Lines(text)
        if format == .vtt {
            guard let first = try lines.next(),
                  first.prefix(while: { !isHorizontalSpace($0) }) == "WEBVTT",
                  !first.contains("-->") else { throw ImportError.invalidWebVTTHeader }
            while let metadata = try lines.next(), !metadata.isEmpty {
                guard !metadata.contains("-->") else { throw ImportError.invalidWebVTTHeader }
            }
        }

        var cues: [Cue] = []
        var seen: Set<Cue> = []
        while let first = try lines.next() {
            guard !first.isEmpty else { continue }
            let firstLine = lines.number
            if format == .vtt, first == "NOTE" || first.hasPrefix("NOTE ") || first.hasPrefix("NOTE\t") {
                try lines.skipBlock()
                continue
            }

            let timing: Substring
            if format == .vtt, first.contains("-->") {
                timing = first
            } else {
                if format == .srt {
                    let index = first.trimmingCharacters(in: .whitespaces)
                    guard !index.isEmpty, index.utf8.allSatisfy(isDigit) else {
                        throw ImportError.missingSRTIndex(firstLine)
                    }
                }
                let next = try lines.next()
                if format == .vtt, first == "STYLE" || first == "REGION", next?.contains("-->") != true {
                    guard cues.isEmpty else { throw ImportError.misplacedWebVTTBlock(firstLine) }
                    if let next, !next.isEmpty { try lines.skipBlock() }
                    continue
                }
                guard let next, !next.isEmpty else { throw ImportError.invalidTiming(firstLine) }
                timing = next
            }

            let timingLine = lines.number
            let fields = timing.split(whereSeparator: isHorizontalSpace)
            guard fields.count >= 3, fields[1] == "-->",
                  format == .vtt ? fields.dropFirst(3).allSatisfy(isCueSetting) : fields.count == 3,
                  let start = milliseconds(fields[0], format: format),
                  let end = milliseconds(fields[2], format: format), end > start else {
                throw ImportError.invalidTiming(timingLine)
            }

            var body = ""
            while let line = try lines.next(), !line.isEmpty {
                if line.contains("-->") {
                    let fields = line.split(whereSeparator: isHorizontalSpace)
                    if format == .vtt || (fields.count >= 3 && fields[1] == "-->" && milliseconds(fields[0], format: .srt) != nil) {
                        throw ImportError.invalidTiming(lines.number)
                    }
                }
                if !body.isEmpty { body.append("\n") }
                body.append(contentsOf: line)
            }
            body = cueText(body)
            guard body.contains(where: { !$0.isWhitespace }) else { throw ImportError.emptyText(timingLine) }
            let cue = Cue(startMilliseconds: start, endMilliseconds: end, text: body)
            guard seen.insert(cue).inserted else { throw ImportError.duplicateCue(timingLine) }
            cues.append(cue)
        }

        guard !cues.isEmpty else { throw ImportError.noCues }
        cues.sort { $0.startMilliseconds < $1.startMilliseconds }
        try Task.checkCancellation()
        return cues
    }

    // 표시용 태그와 엔티티를 처리하지만 번역할 발언과 줄바꿈은 유지한다.
    private static let cueTags = try! NSRegularExpression(
        pattern: #"(?i)<rt(?=[.\s>])[^<>]*>[^<>]*</rt>|</?(?:b|i|u|c|v|lang|ruby|rt|font)(?=[.\s>])[^<>]*>|<(?:[0-9]{2,}:)?[0-9]{2}:[0-9]{2}\.[0-9]{3}>"#
    )

    private static func cueText(_ body: String) -> String {
        var result = body.contains("<")
            ? cueTags.stringByReplacingMatches(in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "")
            : body
        guard result.contains("&") else { return result }
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", "\u{00a0}"),
                                    ("&lrm;", "\u{200e}"), ("&rlm;", "\u{200f}"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }

    private static func isCueSetting(_ field: Substring) -> Bool {
        guard let colon = field.firstIndex(of: ":"), colon != field.startIndex,
              field.index(after: colon) != field.endIndex else { return false }
        guard !field.contains("-->") else { return false }
        switch field[..<colon] {
        case "vertical", "line", "position", "size", "align", "region": return true
        default: return false
        }
    }

    private static func isHorizontalSpace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    private static func decimal(_ field: Substring) -> Int64? {
        guard field.utf8.allSatisfy(isDigit) else { return nil }
        return Int64(field)
    }

    private static func milliseconds(_ timestamp: Substring, format: Format) -> Int64? {
        let clock = timestamp.split(separator: ":", omittingEmptySubsequences: false)
        guard clock.count == 3 || (format == .vtt && clock.count == 2) else { return nil }
        let minute = clock[clock.count - 2]
        let seconds = clock[clock.count - 1].split(separator: format == .srt ? "," : ".", omittingEmptySubsequences: false)
        guard minute.utf8.count == 2, let m = decimal(minute), m < 60,
              seconds.count == 2, seconds[0].utf8.count == 2, seconds[1].utf8.count == 3,
              let s = decimal(seconds[0]), s < 60, let ms = decimal(seconds[1]) else { return nil }

        var h: Int64 = 0
        if clock.count == 3 {
            guard clock[0].utf8.count >= 2, let hour = decimal(clock[0]) else { return nil }
            h = hour
        }
        let (base, hourOverflow) = h.multipliedReportingOverflow(by: 3_600_000)
        guard !hourOverflow else { return nil }
        let (value, overflow) = base.addingReportingOverflow(m * 60_000 + s * 1_000 + ms)
        return overflow ? nil : value
    }

    private static func signature(for cues: [Cue]) throws -> SHA256.Digest {
        var hash = SHA256()
        func append(_ number: Int64) {
            var bytes = number.bigEndian
            withUnsafeBytes(of: &bytes) { hash.update(bufferPointer: $0) }
        }
        // Fixed-width timings and a byte count delimit each cue, even if its text contains NUL or LF.
        for cue in cues {
            try Task.checkCancellation()
            append(cue.startMilliseconds)
            append(cue.endMilliseconds)
            var text = cue.text.precomposedStringWithCanonicalMapping
            append(Int64(text.utf8.count))
            text.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        try Task.checkCancellation()
        return hash.finalize()
    }
}
