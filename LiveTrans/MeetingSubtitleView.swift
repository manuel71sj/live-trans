import CoreMedia
import Foundation
import SwiftUI
import Translation
import UniformTypeIdentifiers

struct MeetingSubtitleView: View {
    let source: Locale.Language
    let target: Locale.Language

    @Environment(\.dismiss) private var dismiss
    @State private var model = SessionModel()
    @State private var choosingFile = false
    @State private var importTask: Task<Void, Never>?
    @State private var importedFile: ImportedFile?
    @State private var failure: String?
    @State private var showsHistory = false

    private struct ImportedFile {
        let name: String
        let title: String
    }

    private static let allowedTypes: [UTType] = {
        let extensions = ["srt", "vtt"]
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        return types.count == extensions.count && !types.contains(where: \.isDynamic)
            ? types : types + [.plainText]
    }()

    private static let displayLocale = Locale(identifier: "ko")

    private var sameLanguage: Bool { source.languageCode == target.languageCode }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("원문: \(name(of: source)) · 번역: \(name(of: target))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.top)
                if let importedFile {
                    preview(importedFile)
                } else {
                    welcome
                }
            }
            .navigationTitle("자막 가져오기")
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
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: Self.allowedTypes) { result in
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
                Text("시간 정보가 있는 SRT(.srt) 또는 WebVTT(.vtt) 자막 파일을 선택하세요.")
                Text("원문과 번역 언어는 메인 화면에서 선택한 값을 사용합니다. 자막은 기기에서만 번역하며, 직접 저장하기 전까지 회의 이력에 남지 않습니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let failure {
                    Text(failure)
                        .foregroundStyle(.red)
                }
                if importTask != nil {
                    ProgressView("자막 파일을 확인하는 중…")
                } else {
                    Button {
                        failure = nil
                        choosingFile = true
                    } label: {
                        Label("자막 파일 선택", systemImage: "doc")
                    }
                    .buttonStyle(.borderedProminent)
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
                ProgressView("기기에서 자막을 번역하는 중…")
                    .controlSize(.small)
            } else if sameLanguage {
                Text("원문과 번역 언어가 같아 원문만 표시합니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()

        List(model.blocks) { block in
            cueRow(block)
        }
        .listStyle(.plain)

        Button {
            showsHistory = true
        } label: {
            Label("회의 이력에 저장…", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.isFinalizingTranslations)
        .padding()
    }

    private func cueRow(_ block: SessionModel.Block) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(Self.timestamp(block.range.start)) – \(Self.timestamp(block.range.end))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(block.source)
            switch block.stage {
            case .original:
                EmptyView()
            case .translating:
                Text("번역 중…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text("번역 실패: \(message)")
                    .font(.callout)
                    .foregroundStyle(.red)
            case .draft, .refined, .retranslated:
                if let translation = block.translation {
                    Text(translation)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }

    private func importFile(_ url: URL) async {
        defer { importTask = nil }
        do {
            let file = try await MeetingSubtitle.read(url)
            try Task.checkCancellation()
            let status: LanguageAvailability.Status
            if sameLanguage {
                status = .installed
            } else {
                status = await Translator.status(from: source, to: target)
            }
            try Task.checkCancellation()
            switch status {
            case .installed:
                break
            case .supported:
                failure = "번역 언어팩이 설치되어 있지 않습니다. 이 창을 닫고 메인 화면에서 설치한 뒤 다시 가져오세요."
                return
            case .unsupported:
                failure = "기기에서 지원하지 않는 번역 언어쌍입니다. 메인 화면에서 언어를 바꾼 뒤 다시 가져오세요."
                return
            @unknown default:
                failure = "이 언어쌍의 기기 내 번역 지원 상태를 확인할 수 없습니다."
                return
            }
            guard MeetingSubtitleImports.insert(file.signature) else {
                failure = "이번 앱 실행에서 이미 가져온 자막입니다."
                return
            }
            model.startImported(cues: file.cues, source: source, target: target)
            importedFile = ImportedFile(name: url.lastPathComponent, title: file.title)
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { showFailure(error) }
        }
    }

    private func showFailure(_ error: any Error) {
        failure = "자막을 가져오지 못했습니다. \(error.localizedDescription)"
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
