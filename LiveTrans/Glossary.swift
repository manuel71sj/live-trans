import Foundation
import Synchronization

struct GlossaryEntry: Codable, Identifiable, Sendable {
    var id = UUID()
    var source = ""
    var correction = ""
    var translation = ""

    var trimmed: Self {
        Self(id: id, source: Self.trim(source), correction: Self.trim(correction), translation: Self.trim(translation))
    }

    var isValid: Bool { !source.isEmpty && (!correction.isEmpty || !translation.isEmpty) }

    private static func trim(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum Glossary {
    static let storageKey = "meetingGlossary"

    enum Stage { case transcription, translation }

    private struct Hint: Encodable {
        let spelling: String
        let preferred: String
    }

    private struct Cache {
        var lastData: Data?
        var entries: [GlossaryEntry] = []
        var regexes: [String: NSRegularExpression] = [:]
    }

    private static let cache = Mutex(Cache())
    private static let particles = "에서는|에서도|에게서|으로부터|로부터|으로서|로서|으로는|에서|에게|한테|께서|까지|부터|으로|처럼|만큼|하고|이랑|에는|에도|은|는|이|가|을|를|의|와|과|에|께|로|도|만|랑"
    private static let copula = "입니다|이에요|예요|이었다|였다|이고|이고요|이라고|라고|이라는|라는"
    private static let nonASCIILatinTokenRegex = try? NSRegularExpression(pattern: #"^[\p{Latin}\p{N}]\p{M}*$"#)

    static func entries(from data: Data) -> [GlossaryEntry] {
        (try? JSONDecoder().decode([GlossaryEntry].self, from: data)) ?? []
    }

    static func currentEntries() -> [GlossaryEntry] {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [] }
        return cache.withLock { state in
            if state.lastData == data { return state.entries }
            let decoded = entries(from: data)
            state.lastData = data
            state.entries = decoded
            state.regexes.removeAll()
            return decoded
        }
    }

    /// 현재 문단에서 실제로 찾은 표기와 이 보정 단계에 필요한 값만 요청에 넣는다.
    static func guidance(_ entries: [GlossaryEntry], stage: Stage, in texts: String...) -> String {
        guard !entries.isEmpty else { return "" }
        let foldedTexts = texts.map(foldingWidth)
        var hints: [Hint] = []
        for entry in entries {
            let preferred = stage == .transcription ? entry.correction : entry.translation
            guard !entry.source.isEmpty, !preferred.isEmpty else { continue }
            let matching: String
            if matches(entry.source, in: foldedTexts) {
                matching = entry.source
            } else if stage == .translation, !entry.correction.isEmpty, matches(entry.correction, in: foldedTexts) {
                matching = entry.correction
            } else {
                continue
            }
            hints.append(Hint(spelling: matching, preferred: preferred))
        }
        guard !hints.isEmpty, let data = try? JSONEncoder().encode(hints) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func foldingWidth(_ text: String) -> String {
        text.folding(options: [.widthInsensitive], locale: nil).precomposedStringWithCanonicalMapping
    }

    private static func matches(_ spelling: String, in texts: [String]) -> Bool {
        let spelling = foldingWidth(spelling)
        var pattern = NSRegularExpression.escapedPattern(for: spelling)
        // 약어·한글·가타카나 용어가 다른 단어의 일부인지 확인한다. 한글 뒤에는 조사를 허용한다.
        if let first = spelling.first {
            if isLatinToken(first) { pattern = "(?<![\\p{Latin}\\p{N}_])" + pattern }
            if isHangul(first) { pattern = "(?<!\\p{Hangul})" + pattern }
            if isKatakana(first) { pattern = "(?<![\\p{Katakana}ー])" + pattern }
        }
        if let last = spelling.last {
            if isLatinToken(last) { pattern += "(?![\\p{Latin}\\p{N}_])" }
            if isHangul(last) {
                pattern += "(?=(?:\(particles)|\(copula))?(?!\\p{Hangul}))"
            }
            if isKatakana(last) { pattern += "(?![\\p{Katakana}ー])" }
        }
        let expression: NSRegularExpression? = cache.withLock { state in
            if let cached = state.regexes[pattern] { return cached }
            guard let compiled = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
            state.regexes[pattern] = compiled
            return compiled
        }
        return texts.contains { text in
            expression?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
    }

    private static func isHangul(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) }
    }

    private static func isKatakana(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x30A1...0x30FA).contains($0.value) || $0.value == 0x30FC }
    }

    private static func isLatinToken(_ character: Character) -> Bool {
        if character.isASCII { return character.isLetter || character.isNumber || character == "_" }
        let value = String(character)
        return nonASCIILatinTokenRegex?.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }
}
