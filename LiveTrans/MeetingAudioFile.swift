import AVFoundation
import CryptoKit
import Foundation
import Speech

nonisolated enum MeetingAudioFile {
    struct File: Sendable {
        let paragraphs: [SessionModel.ImportedParagraph]
        let signature: SHA256.Digest
    }

    @concurrent
    static func read(_ url: URL, locale: Locale) async throws -> File {
        try Task.checkCancellation()
        guard url.isFileURL, ["wav", "m4a", "mp3"].contains(url.pathExtension.lowercased()) else {
            throw ImportError.unsupportedFormat
        }

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let audio: AVAudioFile
        let signature: SHA256.Digest
        do {
            audio = try openAudio(url)
            signature = try digest(of: url)
        } catch {
            try Task.checkCancellation()
            throw ImportError.unreadable
        }

        do {
            let duplicate = await MeetingFileImports.contains(signature, kind: .audio)
            try Task.checkCancellation()
            guard !duplicate else { throw ImportError.duplicate }

            return File(paragraphs: try await analyze(audio, locale: locale), signature: signature)
        } catch {
            // 분석기가 자체 오류로 취소를 알리더라도 호출자에게는 취소로 전달한다.
            try Task.checkCancellation()
            throw error
        }
    }

    /// 내부 녹음 저장소의 CAF만 사용한다. 파일 가져오기 중복 검사나 외부 번역 보정은 거치지 않는다.
    @concurrent
    static func retranscribeRetained(_ url: URL, locale: Locale) async throws -> [SessionModel.ImportedParagraph] {
        try Task.checkCancellation()
        guard url.isFileURL, url.pathExtension == "caf", FileManager.default.fileExists(atPath: url.path) else {
            throw MeetingRetranscription.RevisionError.missingAudio
        }
        do {
            return try await analyze(openAudio(url), locale: locale)
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    private static func openAudio(_ url: URL) throws -> AVAudioFile {
        guard let audio = try? AVAudioFile(forReading: url), audio.length > 0 else { throw ImportError.unreadable }
        return audio
    }

    private static func analyze(_ audio: AVAudioFile, locale: Locale) async throws -> [SessionModel.ImportedParagraph] {
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try Task.checkCancellation()
            try await request.downloadAndInstall()
        }
        try Task.checkCancellation()
        let paragraphs = try await transcribe(audio, with: transcriber)
        try Task.checkCancellation()
        guard !paragraphs.isEmpty else { throw ImportError.noSpeech }
        return paragraphs
    }

    /// 디코딩된 음성이 아니라 컨테이너와 메타데이터까지 포함한 원본 바이트를 비교한다.
    private static func digest(of url: URL) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 256 * 1024) }), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize()
    }

    private static func transcribe(_ audio: AVAudioFile, with transcriber: SpeechTranscriber) async throws -> [SessionModel.ImportedParagraph] {
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        return try await withTaskCancellationHandler {
            // AVAudioFile의 읽기 위치는 이 작업만 소유한다. 자식은 전사 결과만 소비한다.
            async let paragraphs = collect(transcriber, analyzer: analyzer)
            do {
                try Task.checkCancellation()
                guard let end = try await analyzer.analyzeSequence(from: audio) else { throw ImportError.noSpeech }
                try await analyzer.finalizeAndFinish(through: end)
                return try await paragraphs
            } catch {
                await analyzer.cancelAndFinishNow()
                let failure = error as NSError
                if failure.domain == NSOSStatusErrorDomain || failure.domain == AVFoundationErrorDomain {
                    throw ImportError.unreadable
                }
                throw error
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func collect(_ transcriber: SpeechTranscriber, analyzer: SpeechAnalyzer) async throws -> [SessionModel.ImportedParagraph] {
        var paragraphs: [SessionModel.ImportedParagraph] = []
        do {
            for try await result in transcriber.results {
                try Task.checkCancellation()
                guard result.isFinal else { continue }
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                // Apple Speech가 무음 파일에도 마침표 하나를 반환할 수 있다.
                guard text.unicodeScalars.contains(where: { $0.properties.isAlphabetic || $0.properties.numericType != nil }) else {
                    continue
                }
                paragraphs.append(.init(range: result.range, text: text))
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        paragraphs.sort { $0.range.start < $1.range.start }
        return paragraphs
    }

    private enum ImportError: LocalizedError {
        case unsupportedFormat, unreadable, duplicate, noSpeech

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: "WAV(.wav), M4A(.m4a) 또는 MP3(.mp3) 파일을 선택해 주세요."
            case .unreadable: "오디오 파일을 읽을 수 없습니다. 파일이 비었거나 손상되지 않았는지 확인해 주세요."
            case .duplicate: "이번 앱 실행에서 이미 가져온 오디오 파일입니다."
            case .noSpeech: "선택한 언어로 인식된 발화가 없습니다."
            }
        }
    }
}
