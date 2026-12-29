import CoreMedia
import CryptoKit
import Foundation
import SwiftUI
import Translation
import UniformTypeIdentifiers

struct MeetingImportView: View {
    let kind: MeetingFileImports.Kind
    let source: Locale
    let target: Locale.Language

    @Environment(\.dismiss) private var dismiss
    @State private var model = SessionModel()
    @State private var choosingFile = false
    @State private var importTask: Task<Void, Never>?
    @State private var isTranscribing = false
    @State private var importedFile: ImportedFile?
    @State private var failure: String?
    @State private var showsHistory = false

    private struct ImportedFile {
        let name: String
        let title: String
    }

    private static let subtitleTypes: [UTType] = {
        let extensions = ["srt", "vtt"]
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        return types.count == extensions.count && !types.contains(where: \.isDynamic)
            ? types : types + [.plainText]
    }()

    private static let displayLocale = Locale(identifier: "ko")

    private var isAudio: Bool { kind == .audio }
    private var allowedTypes: [UTType] { isAudio ? [.wav, .mpeg4Audio, .mp3] : Self.subtitleTypes }
    private var sameLanguage: Bool { source.language.languageCode == target.languageCode }

    private var importProgress: String {
        if !isAudio { return "자막 파일을 확인하는 중…" }
        return isTranscribing ? "오디오 파일을 기기에서 전사하는 중…" : "번역 언어팩을 확인하는 중…"
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("원문: \(name(of: source.language)) · 번역: \(name(of: target))")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
                    .padding(.horizontal)
                    .padding(.top)
                if let importedFile {
                    preview(importedFile)
                } else {
                    welcome
                }
            }
            .editorialSheetChrome()
            .navigationTitle(isAudio ? "오디오 파일 전사" : "자막 가져오기")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기", role: .cancel) {
                        cancelWork()
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 640, height: 540)
        #endif
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: allowedTypes) { result in
            switch result {
            case .success(let url):
                importTask = Task { await importFile(url) }
            case .failure(let error):
                showFailure(error)
            }
        }
        .sheet(isPresented: $showsHistory) {
            if let importedFile {
                MeetingHistoryView(model: model, suggestedTitle: importedFile.title)
            }
        }
        .onDisappear {
            if !choosingFile && !showsHistory { cancelWork() }
        }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(isAudio
                     ? "WAV(.wav), M4A(.m4a), MP3(.mp3) 오디오 파일을 선택하세요."
                     : "시간 정보가 있는 SRT(.srt) 또는 WebVTT(.vtt) 자막 파일을 선택하세요.")
                Text(isAudio
                     ? "메인 화면에서 선택한 원문 언어 하나로 기기에서 전사한 뒤 번역합니다. 음성 파일은 앱에 저장하지 않으며, 직접 저장할 때만 전사·번역 텍스트와 시간 정보가 회의 이력에 남습니다."
                     : "원문과 번역 언어는 메인 화면에서 선택한 값을 사용합니다. 자막은 기기에서만 번역하며, 직접 저장하기 전까지 회의 이력에 남지 않습니다.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
                if let failure {
                    Text(failure)
                        .foregroundStyle(Palette.onAir)
                }
                if importTask != nil {
                    ProgressView(importProgress)
                } else {
                    Button {
                        failure = nil
                        choosingFile = true
                    } label: {
                        Label(isAudio ? "오디오 파일 선택" : "자막 파일 선택",
                              systemImage: isAudio ? "waveform" : "doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.primary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    @ViewBuilder
    private func preview(_ file: ImportedFile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: file.name)
                .font(.headline)
                .lineLimit(2)
            if model.isFinalizingTranslations {
                ProgressView(isAudio ? "기기에서 전사 결과를 번역하는 중…" : "기기에서 자막을 번역하는 중…")
                    .controlSize(.small)
            } else if sameLanguage {
                Text("원문과 번역 언어가 같아 원문만 표시합니다.")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()

        List(model.blocks) { block in
            paragraphRow(block)
                .listRowBackground(Palette.surface)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.surface)

        Button {
            showsHistory = true
        } label: {
            Label("회의 이력에 저장…", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(.borderedProminent)
        .tint(Palette.primary)
        .disabled(model.isFinalizingTranslations)
        .padding()
    }

    private func paragraphRow(_ block: SessionModel.Block) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(Self.timestamp(block.range.start)) – \(Self.timestamp(block.range.end))")
                .font(Typography.meta)
                .foregroundStyle(Palette.mutedForeground)
            Text(block.source)
                .foregroundStyle(Palette.foreground)
            switch block.stage {
            case .original:
                EmptyView()
            case .translating:
                Text("번역 중…")
                    .font(.callout)
                    .foregroundStyle(Palette.mutedForeground)
            case .failed(let message):
                Text("번역 실패: \(message)")
                    .font(.callout)
                    .foregroundStyle(Palette.onAir)
            case .draft, .refined, .retranslated:
                if let translation = block.translation {
                    Text(translation)
                        .foregroundStyle(Palette.mutedForeground)
                }
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }

    private func importFile(_ url: URL) async {
        defer {
            isTranscribing = false
            importTask = nil
        }
        do {
            try Task.checkCancellation()
            switch kind {
            case .subtitle:
                let file = try await MeetingSubtitle.read(url)
                guard try await translationIsReady() else { return }
                let paragraphs = file.cues.lazy.map { cue in
                    let start = CMTime(value: cue.startMilliseconds, timescale: 1_000)
                    let end = CMTime(value: cue.endMilliseconds, timescale: 1_000)
                    return SessionModel.ImportedParagraph(range: CMTimeRange(start: start, end: end), text: cue.text)
                }
                try publishImport(paragraphs, signature: file.signature, url: url, title: file.title)
            case .audio:
                guard try await translationIsReady() else { return }
                isTranscribing = true
                let file = try await MeetingAudioFile.read(url, locale: source)
                try publishImport(file.paragraphs, signature: file.signature, url: url,
                                  title: url.deletingPathExtension().lastPathComponent)
            }
        } catch {
            if !Task.isCancelled { showFailure(error) }
        }
    }

    private func translationIsReady() async throws -> Bool {
        try Task.checkCancellation()
        if sameLanguage { return true }
        let status = await Translator.status(from: source.language, to: target)
        try Task.checkCancellation()
        switch status {
        case .installed:
            return true
        case .supported:
            failure = "번역 언어팩이 설치되어 있지 않습니다. 이 창을 닫고 메인 화면에서 설치한 뒤 다시 가져오세요."
        case .unsupported:
            failure = "기기에서 지원하지 않는 번역 언어쌍입니다. 메인 화면에서 언어를 바꾼 뒤 다시 가져오세요."
        @unknown default:
            failure = "이 언어쌍의 기기 내 번역 지원 상태를 확인할 수 없습니다."
        }
        return false
    }

    private func publishImport(
        _ paragraphs: some Sequence<SessionModel.ImportedParagraph>, signature: SHA256.Digest, url: URL, title: String
    ) throws {
        try Task.checkCancellation()
        guard MeetingFileImports.insert(signature, kind: kind) else {
            failure = isAudio ? "이번 앱 실행에서 이미 가져온 오디오 파일입니다." : "이번 앱 실행에서 이미 가져온 자막입니다."
            return
        }
        model.startImported(paragraphs: paragraphs, source: source.language, target: target)
        importedFile = ImportedFile(name: url.lastPathComponent, title: title)
    }

    private func showFailure(_ error: any Error) {
        let prefix = isAudio ? "오디오 파일을 가져오지 못했습니다." : "자막을 가져오지 못했습니다."
        failure = "\(prefix) \(error.localizedDescription)"
    }

    private func cancelWork() {
        importTask?.cancel()
        model.cancelImportedTranslation()
    }

    private func name(of language: Locale.Language) -> String {
        let identifier = language.minimalIdentifier
        return Self.displayLocale.localizedString(forIdentifier: identifier) ?? identifier
    }

    private static func timestamp(_ time: CMTime) -> String {
        let milliseconds = CMTimeConvertScale(time, timescale: 1_000, method: .roundHalfAwayFromZero).value
        return String(format: "%02lld:%02lld:%02lld.%03lld",
                      milliseconds / 3_600_000, milliseconds / 60_000 % 60,
                      milliseconds / 1_000 % 60, milliseconds % 1_000)
    }
}
