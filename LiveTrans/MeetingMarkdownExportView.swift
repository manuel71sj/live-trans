import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

struct MeetingMarkdownExportView: View {
    let model: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<MeetingMarkdownExport.Part> = [.transcript]
    @State private var saving = false
    @State private var failure: String?
    #if os(iOS)
    @State private var fileName = "회의 기록"
    @State private var choosingFolder = false
    @State private var request: ExportRequest?
    @State private var replacement: FolderExport?

    private struct ExportRequest: Sendable {
        let data: Data
        let fileName: String
    }

    private struct FolderExport: Sendable {
        let folder: URL
        let request: ExportRequest
    }
    #endif

    private var available: Set<MeetingMarkdownExport.Part> {
        var parts: Set<MeetingMarkdownExport.Part> = []
        if !model.blocks.isEmpty { parts.insert(.transcript) }
        if let summary = model.meetingDrafts[.summary], !summary.items.isEmpty { parts.insert(.summary) }
        if let minutes = model.meetingDrafts[.minutes], !minutes.items.isEmpty { parts.insert(.minutes) }
        return parts
    }

    var body: some View {
        let available = available
        VStack(alignment: .leading, spacing: 16) {
            Text("Markdown 내보내기")
                .font(Typography.heading(size: 15))
                .foregroundStyle(Palette.foreground)
            Text("내보낼 항목을 고르세요. 요약과 회의록은 편집본만 포함합니다.")
                .foregroundStyle(Palette.mutedForeground)
            ForEach(MeetingMarkdownExport.Part.allCases) { part in
                Toggle(part.title, isOn: Binding(
                    get: { selected.contains(part) && available.contains(part) },
                    set: { include in
                        if include { selected.insert(part) } else { selected.remove(part) }
                    }
                ))
                .disabled(!available.contains(part) || saving)
            }
            #if os(iOS)
            TextField("파일 이름", text: $fileName)
                .textFieldStyle(.roundedBorder)
                .disabled(saving)
            #endif
            if let failure { Text(failure).foregroundStyle(Palette.onAir) }
            HStack {
                Spacer()
                Button("닫기", role: .cancel) { dismiss() }.disabled(saving)
                Button {
                    beginExport()
                } label: {
                    if saving { ProgressView().controlSize(.small).accessibilityLabel("저장 중") }
                    else { Text("저장 위치 선택") }
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.primary)
                .disabled(selected.isDisjoint(with: available) || saving)
            }
        }
        .padding(20)
        .background(Palette.background)
        .tint(Palette.primary)
        #if os(macOS)
        .frame(width: 420)
        #else
        .interactiveDismissDisabled(saving)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            defer { request = nil }
            guard let request else { return }
            switch result {
            case .success(let urls):
                if let folder = urls.first { export(FolderExport(folder: folder, request: request), replace: false) }
            case .failure(let error): showFailure(error)
            }
        } onCancellation: {
            request = nil
        }
        .alert("기존 파일을 대체할까요?", isPresented: Binding(
            get: { replacement != nil },
            set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { destination in
            Button("대체", role: .destructive) { export(destination, replace: true) }
            Button("취소", role: .cancel) {}
        } message: { destination in
            Text(destination.request.fileName)
        }
        #endif
    }

    private func beginExport() {
        guard let snapshot = model.snapshot() else { return }
        let parts = selected.intersection(available)
        guard !parts.isEmpty else { return }
        failure = nil
        #if os(iOS)
        let name = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..",
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\0").union(.newlines)) == nil else {
            failure = "폴더 경로가 아닌 파일 이름을 입력해 주세요."
            return
        }
        #endif
        let data = MeetingMarkdownExport.data(snapshot: snapshot, drafts: model.meetingDrafts, selected: parts)
        #if os(macOS)
        let panel = NSSavePanel()
        let type = UTType(filenameExtension: "md") ?? UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = "회의 기록.md"
        panel.canCreateDirectories = true
        saving = true
        panel.begin { result in
            saving = false
            guard result == .OK, let url = panel.url else { return }
            do {
                try MeetingMarkdownExport.write(data, to: url)
                dismiss()
            } catch { showFailure(error) }
        }
        #else
        let markdownName = name.lowercased().hasSuffix(".md") ? name : name + ".md"
        request = ExportRequest(data: data, fileName: markdownName)
        choosingFolder = true
        #endif
    }

    private func showFailure(_ error: any Error) {
        failure = "Markdown을 저장하지 못했습니다. \(error.localizedDescription)"
    }

    #if os(iOS)
    private func export(_ destination: FolderExport, replace: Bool) {
        saving = true
        Task {
            defer { saving = false }
            do {
                if try await Self.save(destination, replace: replace) { dismiss() }
                else { replacement = destination }
            } catch { showFailure(error) }
        }
    }

    @concurrent
    private nonisolated static func save(_ destination: FolderExport, replace: Bool) async throws -> Bool {
        let folder = destination.folder
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var writeError: (any Error)?
        var needsConfirmation = false
        NSFileCoordinator().coordinate(writingItemAt: folder, options: [], error: &coordinationError) { authorizedFolder in
            let file = authorizedFolder.appendingPathComponent(destination.request.fileName, isDirectory: false)
            do {
                if replace { try MeetingMarkdownExport.write(destination.request.data, to: file) }
                else { needsConfirmation = try !MeetingMarkdownExport.writeNew(destination.request.data, to: file) }
            } catch { writeError = error }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
        return !needsConfirmation
    }
    #endif
}
