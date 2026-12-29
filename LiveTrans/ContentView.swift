import Speech
import SwiftUI
import Translation

#if os(macOS)
import AppKit
#endif

struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sourceLocales: [Locale] = []
    @State private var targetLanguages: [Locale.Language] = []
    @State private var sourceLocale: Locale?
    @State private var targetLanguage: Locale.Language?
    /// 원문 언어와 함께 받아 적을 언어. nil이면 원문 언어 하나만 듣는다.
    @State private var secondaryLocale: Locale?
    @State private var model = SessionModel()
    @State private var pairStatus: LanguageAvailability.Status?
    /// 설치가 필요한 언어쌍의 원문 언어
    @State private var downloadSource: Locale.Language?
    @State private var downloadConfiguration: TranslationSession.Configuration?
    @State private var scrollPosition = ScrollPosition(idType: UUID.self, edge: .bottom)
    @State private var showsMeetingSearch = false
    @State private var fileImport: MeetingFileImports.Kind?
    @State private var recordNextMeeting = false
    @State private var showsRecordings = false
    @State private var paragraphDestination: UUID?
    @State private var selectedBlock: UUID?
    #if os(macOS)
    @State private var hoveredBlock: UUID?
    @FocusState private var focusedBlockAction: UUID?
    #endif
    @State private var meetingEditor: MeetingEditor?
    /// 폭이 stackedBelowWidth보다 좁으면 원문 위·번역 아래로 쌓는다.
    @State private var isNarrow = false
    #if os(iOS)
    @State private var showsSettings = false
    #endif
    @AppStorage(SettingsKey.fontFamily) private var fontFamily = ""
    @AppStorage(SettingsKey.fontSize) private var fontSize = 15.0
    #if os(macOS)
    @AppStorage(SettingsKey.inputDeviceUID) private var inputDeviceUID = ""
    @State private var selectedApp: AppAudioTarget?
    /// 마이크로 듣는 중일 때 시작하면서 실제로 연 입력 장치
    @State private var runningInput: AudioInputDevice?
    /// 멈춰 있을 때 다음 시작에 쓸 입력 장치
    @State private var nextInput: AudioInputDevice?
    @State private var inputSwitchTask: Task<Void, Never>?
    @State private var captureAction: Task<Void, Never>?
    @State private var floatingPanel: NSPanel?
    @State private var floatingOwner = NSView()
    #endif

    private enum MeetingEditor: Identifiable {
        case notes(UUID)
        case paragraph(UUID)
        case speaker(UUID)
        case drafts(UUID)
        case export(UUID)
        case recording(UUID, Double)

        var id: UUID {
            switch self {
            case .notes(let id), .paragraph(let id), .speaker(let id), .drafts(let id), .export(let id), .recording(let id, _): id
            }
        }
    }

    /// 스크롤 추적용: 내용 높이와, 그 시점에 맨 아래를 보고 있었는지
    private struct ScrollState: Equatable {
        var contentHeight: CGFloat
        var isAtBottom: Bool
    }

    /// 원문·번역 두 열이 이 폭을 넘지 않게 해 한 줄이 너무 길어지지 않게 한다.
    private static let maxReadingWidth: CGFloat = 1080

    /// 이보다 좁으면 두 열이 너무 좁아지므로 쌓는다. size class 대신 실제 폭으로 가른다
    /// (iPhone 세로 402pt는 쌓고, 가로·iPad·macOS 최소 폭 760pt는 2열).
    private nonisolated static let stackedBelowWidth: CGFloat = 600

    var body: some View {
        VStack(spacing: 0) {
            header
                .font(Typography.heading(size: 13))
                .foregroundStyle(Palette.mutedForeground)
                .background(Palette.background)
            Palette.rule.frame(height: 1)
            if model.blocks.isEmpty && !showsLiveRow {
                emptyState
            } else {
                transcript
            }
            Palette.rule.frame(height: 1)
            footer
        }
        .background(Palette.surface)
        .tint(Palette.primary)
        .onGeometryChange(for: Bool.self) { $0.size.width < Self.stackedBelowWidth } action: { isNarrow = $0 }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 420)
        .background(FloatingWindowAnchor(view: floatingOwner))
        #endif
        .toolbar {
            #if os(macOS)
            ToolbarItemGroup(placement: .navigation) {
                languagePickers
                AudioSourceMenu(
                    selectedAppID: selectedApp?.id,
                    isEnabled: !model.isBusy && !model.isRunning,
                    select: { selectedApp = $0 }
                )
            }
            ToolbarItemGroup(placement: .principal) {
                Button {
                    showsMeetingSearch = true
                } label: {
                    Label("현재 회의 검색", systemImage: "magnifyingglass")
                        .labelStyle(.iconOnly)
                }
                .help("현재 회의 검색 (⌘F)")
                .keyboardShortcut("f")
                Menu {
                    Button("자막 가져오기", systemImage: "captions.bubble") { fileImport = .subtitle }
                    Button("오디오 파일 전사", systemImage: "waveform") { fileImport = .audio }
                } label: {
                    Label("파일 가져오기", systemImage: "square.and.arrow.down")
                        .labelStyle(.iconOnly)
                }
                .help("파일 가져오기")
                .disabled(sourceLocale == nil || targetLanguage == nil)
                Menu {
                    Toggle("이번 회의 녹음 보관", isOn: $recordNextMeeting)
                        .disabled(model.isRunning || model.isBusy)
                    Button("녹음 이력", systemImage: "waveform") { showsRecordings = true }
                } label: {
                    Label("녹음", systemImage: "record.circle")
                        .labelStyle(.iconOnly)
                }
                .help("녹음")
                Button {
                    if let id = model.sessionID { meetingEditor = .notes(id) }
                } label: {
                    Label("회의 메모", systemImage: "note.text")
                        .labelStyle(.iconOnly)
                }
                .help("회의 메모")
                .disabled(model.sessionID == nil)
                Button {
                    if let id = model.sessionID { meetingEditor = .drafts(id) }
                } label: {
                    Label("요약·회의록", systemImage: "doc.text")
                        .labelStyle(.iconOnly)
                }
                .help("요약·회의록")
                .disabled(model.sessionID == nil)
                Button {
                    if let id = model.sessionID { meetingEditor = .export(id) }
                } label: {
                    Label("Markdown 내보내기", systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                }
                .help("Markdown 내보내기")
                .disabled(model.sessionID == nil)
                Button(action: showFloatingTranslation) {
                    Label("플로팅 번역", systemImage: "macwindow.on.rectangle")
                        .labelStyle(.iconOnly)
                }
                .help("플로팅 번역")
            }
            #else
            // iPhone 세로 폭에는 Picker 세 개가 들어가지 않아 메뉴 하나로 묶는다.
            ToolbarItem(placement: .topBarLeading) {
                Menu("언어", systemImage: "globe") {
                    languagePickers
                        .pickerStyle(.menu)
                }
            }
            #endif
            ToolbarItemGroup(placement: .primaryAction) {
                #if os(iOS)
                Button {
                    showsMeetingSearch = true
                } label: {
                    Label("현재 회의 검색", systemImage: "magnifyingglass")
                        .labelStyle(.iconOnly)
                }
                .keyboardShortcut("f")
                Menu {
                    Button("자막 가져오기", systemImage: "captions.bubble") { fileImport = .subtitle }
                    Button("오디오 파일 전사", systemImage: "waveform") { fileImport = .audio }
                } label: {
                    Label("파일 가져오기", systemImage: "square.and.arrow.down")
                        .labelStyle(.iconOnly)
                }
                .disabled(sourceLocale == nil || targetLanguage == nil)
                Menu {
                    Toggle("이번 회의 녹음 보관", isOn: $recordNextMeeting)
                        .disabled(model.isRunning || model.isBusy)
                    Button("녹음 이력", systemImage: "waveform") { showsRecordings = true }
                } label: {
                    Label("녹음", systemImage: "record.circle")
                        .labelStyle(.iconOnly)
                }
                Button {
                    if let id = model.sessionID { meetingEditor = .notes(id) }
                } label: {
                    Label("회의 메모", systemImage: "note.text")
                        .labelStyle(.iconOnly)
                }
                .disabled(model.sessionID == nil)
                Button {
                    if let id = model.sessionID { meetingEditor = .drafts(id) }
                } label: {
                    Label("요약·회의록", systemImage: "doc.text")
                        .labelStyle(.iconOnly)
                }
                .disabled(model.sessionID == nil)
                Button {
                    if let id = model.sessionID { meetingEditor = .export(id) }
                } label: {
                    Label("Markdown 내보내기", systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                }
                .disabled(model.sessionID == nil)
                #endif
                Button {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(allSourceText, forType: .string)
                    #else
                    UIPasteboard.general.string = allSourceText
                    #endif
                } label: {
                    Label("원문 복사", systemImage: "doc.on.doc")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(allSourceText.isEmpty)
                Button {
                    #if os(macOS)
                    guard captureAction == nil else { return }
                    captureAction = Task {
                        defer { captureAction = nil }
                        await toggleCapture()
                    }
                    #else
                    Task { await toggleCapture() }
                    #endif
                } label: {
                    Label(model.isRunning ? "중지" : "시작", systemImage: model.isRunning ? "stop.fill" : "record.circle")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.isRunning ? Palette.onAir : Palette.primary)
                .disabled(model.isBusy || (!model.isRunning && pairStatus != .installed))
                #if os(iOS)
                Button {
                    showsSettings = true
                } label: {
                    Label("설정", systemImage: "gearshape")
                }
                #endif
            }
        }
        .toolbar(removing: .title)
        .sheet(isPresented: $showsMeetingSearch, onDismiss: revealParagraphDestination) {
            MeetingSearchView(model: model) { id in
                paragraphDestination = id
                showsMeetingSearch = false
            }
            .id(model.sessionID)
        }
        .sheet(item: $fileImport) { kind in
            if let sourceLocale, let targetLanguage {
                MeetingImportView(kind: kind, source: sourceLocale, target: targetLanguage)
            }
        }
        .sheet(isPresented: $showsRecordings, onDismiss: refreshRecording) {
            MeetingRecordingListView()
        }
        .sheet(item: $meetingEditor, onDismiss: revealParagraphDestination) { editor in
            switch editor {
            case .recording(let id, let start):
                MeetingRecordingPlayerView(recordingID: id, startAt: start)
                    .onDisappear(perform: refreshRecording)
            case .export:
                MeetingMarkdownExportView(model: model)
            case .drafts:
                MeetingDraftView(model: model) { id in
                    paragraphDestination = id
                    meetingEditor = nil
                }
            case .notes(let id):
                MeetingTextEditor(title: "회의 메모", text: model.notes, onSave: { text in
                    model.saveNotes(text, session: id)
                })
            case .speaker(let id):
                if let session = model.sessionID, let block = model.blocks.first(where: { $0.id == id }) {
                    MeetingSpeakerEditor(channel: block.channel, name: block.speakerName) { name in
                        model.setSpeakerName(name, paragraph: id, session: session)
                    }
                }
            case .paragraph(let id):
                if let block = model.blocks.first(where: { $0.id == id }) {
                    MeetingTextEditor(title: "전사 편집", text: block.effectiveSource, block: block, onSave: { text in
                        model.editTranscript(text, paragraph: id)
                    }, onRetranslate: { text in
                        model.editTranscript(text, paragraph: id)
                        Task { await model.retranslate(paragraph: id) }
                    })
                }
            }
        }
        .onChange(of: model.sessionID) {
            selectedBlock = nil
            paragraphDestination = nil
            meetingEditor = nil
            recordNextMeeting = false
        }
        #if os(iOS)
        .sheet(isPresented: $showsSettings) {
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("완료") { showsSettings = false }
                        }
                    }
            }
        }
        // 듣는 중에는 화면이 자동으로 잠기지 않게 한다.
        .onChange(of: model.isRunning) {
            UIApplication.shared.isIdleTimerDisabled = model.isRunning
        }
        #endif
        .task {
            sourceLocales = await SpeechTranscriber.supportedLocales
                .sorted { name(of: $0) < name(of: $1) }
            targetLanguages = await Self.translationLanguages()
                .sorted { name(of: $0) < name(of: $1) }
            sourceLocale = sourceLocales.first { $0.language.languageCode == "ja" }
            targetLanguage = targetLanguages.first { $0.languageCode == "ko" }
        }
        .task(id: [sourceLocale?.identifier, targetLanguage?.maximalIdentifier, secondaryLocale?.identifier]) {
            pairStatus = nil
            guard let required = await requiredPairStatus() else { return }
            // 그사이 언어쌍이 바뀌어 취소됐으면 이전 쌍의 결과를 반영하지 않는다.
            guard !Task.isCancelled else { return }
            pairStatus = required.status
            downloadSource = required.source
        }
        #if os(macOS)
        .onDisappear {
            floatingPanel?.close()
            floatingPanel = nil
            let action = captureAction
            let switching = inputSwitchTask
            action?.cancel()
            switching?.cancel()
            Task {
                // 시작이나 입력 전환 중 닫혀도 해당 작업과 중지를 겹쳐 실행하지 않는다.
                await action?.value
                await switching?.value
                await model.stop()
            }
        }
        // 한 번에 한 장치만 열고, 전환 중 선택이 바뀌면 최신 설정을 이어서 반영한다.
        .onChange(of: inputDeviceUID) {
            guard model.isRunning, model.runningApp == nil, !model.isBusy, inputSwitchTask == nil else { return }
            inputSwitchTask = Task {
                defer { inputSwitchTask = nil }
                var appliedSelection: String
                repeat {
                    appliedSelection = inputDeviceUID
                    let device = selectedInput
                    let input = device ?? AudioInputDevices.systemDefault()
                    await model.switchInput(to: device?.id)
                    runningInput = model.isRunning ? input : nil
                } while !Task.isCancelled && model.isRunning && appliedSelection != inputDeviceUID
            }
        }
        // 설정을 바꾸거나 장치가 연결·분리되거나 시스템 기본 입력이 바뀌면 다시 고른다.
        .task(id: inputDeviceUID) {
            resolveNextInput()
            for await _ in AudioInputDevices.changes() {
                resolveNextInput()
            }
        }
        #endif
        .translationTask(downloadConfiguration) { @concurrent session in
            // 시스템 다운로드 시트를 띄운다. 사용자가 취소해도 상태를 다시 확인한다.
            try? await session.prepareTranslation()
            await finishDownload()
        }
    }

    private func toggleCapture() async {
        guard !Task.isCancelled else { return }
        if model.isRunning {
            await model.stop()
        } else if let sourceLocale, let targetLanguage {
            #if os(macOS)
            if let selectedApp {
                await model.start(locale: sourceLocale, secondary: secondaryLocale, target: targetLanguage,
                                  source: .app(selectedApp), record: recordNextMeeting)
            } else {
                // 저장된 장치가 지금 연결돼 있지 않으면 시스템 기본 입력 장치로 듣는다.
                let device = selectedInput
                await model.start(locale: sourceLocale, secondary: secondaryLocale, target: targetLanguage,
                                  source: .microphone(device?.id), record: recordNextMeeting)
                if model.isRunning { runningInput = device ?? AudioInputDevices.systemDefault() }
            }
            #else
            await model.start(locale: sourceLocale, secondary: secondaryLocale, target: targetLanguage,
                              source: .microphone(nil), record: recordNextMeeting)
            #endif
        }
    }

    @ViewBuilder
    private var languagePickers: some View {
        Picker("원문 언어", selection: $sourceLocale) {
            ForEach(sourceLocales, id: \.identifier) { locale in
                Text(name(of: locale)).tag(Optional(locale))
            }
        }
        .help("원문 언어")
        Picker("함께 들을 언어", selection: $secondaryLocale) {
            Text("없음").tag(Locale?.none)
            if let korean = sourceLocales.first(where: { $0.language.languageCode == "ko" }) {
                Text(name(of: korean)).tag(Optional(korean))
            }
        }
        .help("함께 들을 언어")
        Picker("번역 언어", selection: $targetLanguage) {
            ForEach(targetLanguages, id: \.maximalIdentifier) { language in
                Text(name(of: language)).tag(Optional(language))
            }
        }
        .help("번역 언어")
    }

    /// 좁은 폭에서는 열 머리를 쌓으면 두 줄이 되므로 한 줄로 쓴다.
    @ViewBuilder
    private var header: some View {
        let source = Text(sourceLocale.map(name(of:)) ?? "원문")
        let target = Text(targetLanguage.map(name(of:)) ?? "번역")
        if isNarrow {
            Text("\(source) → \(target)")
                .tracking(0.3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        } else {
            columns(source: source.tracking(0.3), target: target.tracking(0.3), verticalPadding: 8)
        }
    }

    /// 대역본처럼 원문은 왼쪽, 번역은 오른쪽 열에 같은 높이로 맞춘다. 두 열 폭은 같다.
    /// 좁은 폭에서는 원문 위·번역 아래로 쌓고 문단 아래에 괘선을 긋는다.
    @ViewBuilder
    private func columns(source: some View, target: some View, verticalPadding: CGFloat = 14) -> some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: 6) {
                source
                target
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, verticalPadding)
            .overlay(alignment: .bottom) {
                Palette.rule.frame(height: 1)
            }
        } else {
            wideColumns(source: source, target: target, verticalPadding: verticalPadding)
        }
    }

    private func wideColumns(source: some View, target: some View, verticalPadding: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            source
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
            target
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
        }
        // 여백을 괘선 배경 안에 두어 문단 사이에서 괘선이 끊기지 않게 한다.
        .padding(.vertical, verticalPadding)
        .frame(maxWidth: Self.maxReadingWidth)
        .frame(maxWidth: .infinity)
        // 가운데 세로 괘선이 원문과 번역을 나눈다.
        .background {
            Rectangle()
                .fill(Palette.rule)
                .frame(width: 1)
        }
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.blocks) { block in
                    #if os(macOS)
                    let showsActions = hoveredBlock == block.id || selectedBlock == block.id || focusedBlockAction == block.id
                    #endif
                    columns(
                        source: VStack(alignment: .leading, spacing: 8) {
                            MeetingSpeakerAttribution(channel: block.channel, name: block.speakerName)
                            HStack(alignment: .top, spacing: 8) {
                                Text(block.source)
                                    .foregroundStyle(Palette.foreground)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                HStack(spacing: 6) {
                                    Button {
                                        meetingEditor = .speaker(block.id)
                                    } label: {
                                        Label(block.speakerName == nil ? "화자명 지정" : "화자명 변경", systemImage: "person.crop.circle")
                                            .labelStyle(.iconOnly)
                                    }
                                    .buttonStyle(.borderless)
                                    .help(block.speakerName == nil ? "화자명 지정" : "화자명 변경")
                                    #if os(macOS)
                                    .focused($focusedBlockAction, equals: block.id)
                                    #endif
                                    .disabled(model.isBusy)
                                    if let recording = model.recording, !MeetingRecordingPlayback.shared.isUnavailable(recording.id),
                                       block.range.start.seconds >= 0, block.range.start.seconds < recording.duration {
                                        Button {
                                            meetingEditor = .recording(recording.id, block.range.start.seconds)
                                        } label: {
                                            Label("이 문단 시점 재생", systemImage: "play.circle")
                                                .labelStyle(.iconOnly)
                                        }
                                        .buttonStyle(.borderless)
                                        .help("이 문단 시점 재생")
                                        #if os(macOS)
                                        .focused($focusedBlockAction, equals: block.id)
                                        #endif
                                        .disabled(model.isBusy || model.isRunning)
                                    }
                                    if model.canEditTranscript {
                                        Button {
                                            meetingEditor = .paragraph(block.id)
                                        } label: {
                                            Label("전사 편집", systemImage: "pencil")
                                                .labelStyle(.iconOnly)
                                        }
                                        .buttonStyle(.borderless)
                                        .help("전사 편집")
                                        #if os(macOS)
                                        .focused($focusedBlockAction, equals: block.id)
                                        #endif
                                        .disabled(block.retranslation == .running)
                                    }
                                }
                                .foregroundStyle(selectedBlock == block.id ? Palette.primary : Palette.mutedForeground)
                                #if os(macOS)
                                .opacity(showsActions ? 1.0 : 0.0)
                                .animation(Motion.gentle(0.14), value: showsActions)
                                #else
                                .opacity(0.85)
                                #endif
                            }
                            // 보정된 전사는 원문과 다를 때만 원문 아래에 보인다.
                            if let corrected = block.corrected, corrected != block.source {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("교정")
                                        .editorialTag(foreground: Palette.primary)
                                    Text(corrected)
                                        .foregroundStyle(Palette.refined)
                                }
                            }
                            if let edited = block.edited {
                                Text("편집본").font(Typography.caption).foregroundStyle(Palette.mutedForeground)
                                Text(edited).foregroundStyle(Palette.foreground)
                            }
                        }
                        .font(sourceFont)
                        .lineSpacing(6),
                        target: VStack(alignment: .leading, spacing: 6) {
                            Text(translationText(for: block))
                                .font(translationFont)
                                .lineSpacing(5)
                                .foregroundStyle(color(of: block.stage))
                                // 색을 못 구분해도 알 수 있게 1차 번역에만 점선 밑줄을 긋는다.
                                .underline(block.stage == .draft, pattern: .dot, color: Palette.draft)
                                .animation(reduceMotion ? Motion.gentle(0.15) : Motion.snappy(0.24), value: block.stage)
                            if block.isTranslationOutdated {
                                Text("편집 전 전사를 번역한 결과입니다.")
                                    .font(Typography.caption)
                                    .foregroundStyle(Palette.draft)
                            }
                            switch block.retranslation {
                            case .running:
                                Text("이 문단 다시 번역 중…").font(Typography.caption)
                            case .failed(let message):
                                Text("재번역 실패: \(message)").font(Typography.caption).foregroundStyle(Palette.draft)
                            case .idle:
                                EmptyView()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    )
                    .background(Palette.primary.opacity(selectedBlock == block.id ? 0.06 : 0))
                    .overlay(alignment: .top) {
                        if selectedBlock == block.id {
                            Palette.primary.opacity(0.35).frame(height: 1)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if selectedBlock == block.id {
                            Palette.primary.opacity(0.35).frame(height: 1)
                        }
                    }
                    .animation(reduceMotion ? Motion.gentle(0.14) : Motion.snappy(0.20), value: selectedBlock == block.id)
                    #if os(macOS)
                    .onHover { isHovering in
                        if isHovering {
                            hoveredBlock = block.id
                        } else if hoveredBlock == block.id {
                            hoveredBlock = nil
                        }
                    }
                    #endif
                    .id(block.id)
                }
                if showsLiveRow {
                    liveRow
                }
            }
            .scrollTargetLayout()
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($scrollPosition)
        // 내용이 늘었을 때 직전에 맨 아래를 보고 있었으면 따라 내려가고, 위로 올려 둔 상태면 그대로 둔다.
        .onScrollGeometryChange(for: ScrollState.self) { geometry in
            ScrollState(
                contentHeight: geometry.contentSize.height,
                // 1pt는 소수점 픽셀 오차만 흡수한다. 조금이라도 위로 올리면 맨 아래가 아니다.
                isAtBottom: geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 1
            )
        } action: { old, new in
            if new.contentHeight != old.contentHeight, old.isAtBottom {
                scrollPosition.scrollTo(edge: .bottom)
            }
        }
    }

    private func refreshRecording() {
        Task { await model.refreshRecording() }
    }

    private func revealParagraphDestination() {
        guard let id = paragraphDestination else { return }
        paragraphDestination = nil
        selectedBlock = id
        scrollPosition.scrollTo(id: id, anchor: .top)
    }

    /// 설정의 본문 글꼴·크기. 번역은 원문보다 한 단계(2pt) 크다.
    private var sourceFont: Font { Typography.body(family: fontFamily, size: fontSize) }
    private var translationFont: Font { Typography.body(family: fontFamily, size: fontSize + 2) }

    private var showsLiveRow: Bool {
        model.isRunning || !model.pending.isEmpty || !model.volatile.isEmpty
    }

    /// 진행 중 문단: 확정 원문을 이어 쓰고 전사 중 텍스트를 옅게 끝에 붙인다.
    /// 가운데 괘선 위에 송출등을 켜서 지금 듣고 있는 자리임을 보여 준다.
    private var liveRow: some View {
        let confirmed = model.pending.joined(separator: " ")
        let isEmpty = confirmed.isEmpty && model.volatile.isEmpty
        return columns(
            source: Group {
                if isEmpty {
                    Text("말하면 여기에 받아 적습니다.")
                        .foregroundStyle(Palette.mutedForeground)
                } else {
                    Text("\(confirmed)\(confirmed.isEmpty ? "" : " ")\(Text(model.volatile).foregroundStyle(Palette.mutedForeground))")
                        .foregroundStyle(Palette.foreground)
                }
            }
            .font(sourceFont)
            .lineSpacing(5),
            target: Text(liveStatus)
                .font(Typography.label)
                .fontWeight(.semibold)
                .foregroundStyle(Palette.onAir)
        )
        .overlay(alignment: .top) {
            // 듣는 중이라는 건 글자가 알려 주므로 표시등은 깜빡이지 않고 켜져만 있다.
            // 쌓은 레이아웃에는 가운데 괘선이 없어 표시등도 켜지 않는다.
            if !isNarrow {
                Circle()
                    .fill(Palette.onAir)
                    .frame(width: 9, height: 9)
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(Palette.surface))
                    .scaleEffect(reduceMotion ? 1 : (model.isRunning ? 1 : 0.92))
                    .opacity(model.isRunning ? 1 : 0)
                    .animation(reduceMotion ? Motion.gentle(0.15) : Motion.snappy(0.20), value: model.isRunning)
                    .accessibilityHidden(true)
                    .padding(.top, 15)
            }
        }
    }

    private var liveStatus: String {
        guard model.isRunning else { return "" }
        #if os(macOS)
        if model.isWaitingForAppAudio {
            return "앱 재생 대기 중 · 재생 중이라면 시스템 오디오 녹음 권한을 확인하세요."
        }
        #endif
        return "듣는 중"
    }

    /// 시작 전에도 실제 화면과 같은 2열 첫 줄 자리에 무엇이 쌓일지 적어 둔다.
    private var emptyState: some View {
        VStack(spacing: 0) {
            columns(
                source: Text("시작을 누르면 말한 내용이 여기에 쌓입니다.")
                    .font(sourceFont),
                target: Text("번역은 문단마다 이쪽에 붙습니다.")
                    .font(translationFont)
            )
            .foregroundStyle(Palette.mutedForeground)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if !isNarrow {
                Rectangle()
                    .fill(Palette.rule)
                    .frame(width: 1)
            }
        }
    }

    #if os(macOS)
    private func showFloatingTranslation() {
        if let floatingPanel {
            floatingPanel.makeKeyAndOrderFront(nil)
            return
        }
        guard let mainWindow = floatingOwner.window else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 250),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered, defer: false
        )
        panel.title = "플로팅 번역"
        panel.minSize = NSSize(width: 260, height: 140)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.setFrameTopLeftPoint(NSPoint(x: mainWindow.frame.maxX - panel.frame.width, y: mainWindow.frame.maxY))
        let scroll = $scrollPosition
        let selection = $selectedBlock
        panel.contentView = NSHostingView(rootView: FloatingTranslationView(model: model) { [weak mainWindow, weak panel] id in
            guard let mainWindow else { return }
            panel?.orderOut(nil)
            NSApp.activate()
            mainWindow.makeKeyAndOrderFront(nil)
            selection.wrappedValue = id
            scroll.wrappedValue.scrollTo(id: id, anchor: .top)
        })
        floatingPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    /// 듣는 중에는 시작할 때 연 장치, 멈춰 있을 때는 다음 시작에 쓸 장치.
    private var currentInput: AudioInputDevice? {
        model.isRunning ? runningInput : nextInput
    }

    /// 고른 장치가 연결돼 있으면 그 장치, 아니면 시스템 기본 입력 장치
    private func resolveNextInput() {
        nextInput = selectedInput ?? AudioInputDevices.systemDefault()
    }

    /// 설정에서 고른 장치. 시스템 기본을 골랐거나 그 장치가 지금 연결돼 있지 않으면 nil
    private var selectedInput: AudioInputDevice? {
        AudioInputDevices.all().first { $0.uid == inputDeviceUID }
    }
    #endif

    /// 왼쪽은 입력 장치와 설치·지원·상태 안내, 오른쪽은 번역 단계 색 범례.
    /// 좁은 폭에서는 한 줄에 다 들어가지 않아 안내 줄 아래에 범례 줄을 둔다.
    private var footer: some View {
        Group {
            if isNarrow {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) { footerNotices }
                    legend
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    footerNotices
                    Spacer(minLength: 16)
                    legend
                }
            }
        }
        .font(Typography.caption)
        .foregroundStyle(Palette.mutedForeground)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Palette.background)
    }

    @ViewBuilder
    private var footerNotices: some View {
        #if os(macOS)
        if let app = model.isRunning ? model.runningApp : selectedApp {
            Label(app.name, systemImage: "waveform")
                .help("앱 오디오: \(app.name) (\(app.id))")
        } else if let currentInput {
            Label(currentInput.name, systemImage: "mic")
                .help("입력 장치")
        }
        #endif
        if pairStatus == .supported {
            Text("번역 언어팩 설치가 필요합니다.")
            Button("설치") {
                downloadConfiguration = .init(source: downloadSource, target: targetLanguage)
            }
            .controlSize(.small)
        } else if pairStatus == .unsupported {
            Text("지원하지 않는 언어쌍입니다.")
        }
        if let recordingFailure = model.recordingFailure {
            Text(recordingFailure).foregroundStyle(Palette.onAir)
        } else if model.recordingAwaitingSave {
            Text("녹음 보관을 완료하지 못했습니다. 녹음 이력에서 다시 시도할 수 있습니다.")
                .foregroundStyle(Palette.onAir)
        } else if model.isRecordingMeeting {
            Label("이번 회의 녹음 중", systemImage: "record.circle")
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(Palette.onAir)
        } else if recordNextMeeting && !model.isRunning {
            Text("다음 시작 시 이번 회의 녹음")
        }
        if !model.status.isEmpty {
            Text(model.status)
        }
        if model.isFinalizingTranslations {
            Text("번역·후보정 마무리 중…")
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            Text("번역 중").foregroundStyle(Palette.translating)
            Text("1차 번역").foregroundStyle(Palette.draft)
                .underline(pattern: .dot, color: Palette.draft)
            Text("보정본").foregroundStyle(Palette.refined)
        }
        .fontWeight(.medium)
    }

    private func finishDownload() async {
        downloadConfiguration = nil
        guard let required = await requiredPairStatus() else { return }
        pairStatus = required.status
        downloadSource = required.source
    }

    /// 번역에 필요한 언어쌍(원문 → 번역, 함께 들을 언어가 한국어면 한국어 → 번역도)을 모두 확인한다.
    /// 하나라도 지원하지 않으면 unsupported, 아니면 설치가 필요한 쌍이 있으면 supported(그 쌍의 원문 언어를 함께 돌려준다).
    private func requiredPairStatus() async -> (status: LanguageAvailability.Status, source: Locale.Language?)? {
        guard let sourceLocale, let targetLanguage else { return nil }
        var sources = [sourceLocale.language]
        if let secondaryLocale, targetLanguage.languageCode != "ko" {
            sources.append(secondaryLocale.language)
        }
        var result: (status: LanguageAvailability.Status, source: Locale.Language?) = (.installed, nil)
        for source in sources {
            switch await Translator.status(from: source, to: targetLanguage) {
            case .unsupported: return (.unsupported, nil)
            case .supported where result.status == .installed: result = (.supported, source)
            default: break
            }
        }
        return result
    }

    /// 블록 원문과 진행 중 확정 원문을 문단마다 빈 줄로 구분한다. 확정 전(전사 중) 텍스트는 뺀다.
    private var allSourceText: String {
        var paragraphs = model.blocks.map(\.source)
        if !model.pending.isEmpty {
            paragraphs.append(model.pending.joined(separator: " "))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private func translationText(for block: SessionModel.Block) -> String {
        if case let .failed(message) = block.stage { return "번역 실패: \(message)" }
        return block.translation ?? "번역 중…"
    }

    /// 번역 중은 보조 회색, 1차 번역은 호박색, 보정본은 브랜드 블루.
    private func color(of stage: SessionModel.Block.Stage) -> Color {
        switch stage {
        case .translating: Palette.translating
        case .draft, .failed: Palette.draft
        case .refined: Palette.refined
        case .original, .retranslated: Palette.foreground
        }
    }

    private nonisolated static func translationLanguages() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    /// 화면 문구가 한국어이므로 언어 이름도 한국어로 보인다.
    private static let displayLocale = Locale(identifier: "ko")

    private func name(of locale: Locale) -> String {
        Self.displayLocale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    private func name(of language: Locale.Language) -> String {
        Self.displayLocale.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }
}

#if os(macOS)
/// 메뉴를 열 때마다 지금 고를 수 있는 앱을 표시한다.
private struct AudioSourceMenu: NSViewRepresentable {
    let selectedAppID: String?
    let isEnabled: Bool
    let select: (AppAudioTarget?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedAppID: selectedAppID, select: select)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.addItem(withTitle: "오디오 입력")
        button.menu?.autoenablesItems = false
        button.menu?.delegate = context.coordinator
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        button.isEnabled = isEnabled
        context.coordinator.selectedAppID = selectedAppID
        context.coordinator.select = select
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        var selectedAppID: String?
        var select: (AppAudioTarget?) -> Void

        init(selectedAppID: String?, select: @escaping (AppAudioTarget?) -> Void) {
            self.selectedAppID = selectedAppID
            self.select = select
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            // 첫 행은 pull-down 버튼에 표시할 제목으로 남겨 둔다.
            while menu.numberOfItems > 1 { menu.removeItem(at: 1) }
            let microphone = NSMenuItem(title: "마이크", action: #selector(selectMicrophone), keyEquivalent: "")
            microphone.target = self
            microphone.state = selectedAppID == nil ? .on : .off
            menu.addItem(microphone)
            menu.addItem(.separator())

            let apps = AppAudioTarget.available()
            let nameCounts = Dictionary(apps.lazy.map { ($0.name, 1) }, uniquingKeysWith: +)
            for app in apps {
                let title = nameCounts[app.name] == 1 ? app.name : "\(app.name) (\(app.id))"
                let item = NSMenuItem(title: title, action: #selector(selectApp(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = app
                item.state = app.id == selectedAppID ? .on : .off
                menu.addItem(item)
            }
            if apps.isEmpty {
                let item = NSMenuItem(title: "실행 중인 앱이 없습니다", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        @objc private func selectMicrophone() {
            select(nil)
        }

        @objc private func selectApp(_ item: NSMenuItem) {
            if let app = item.representedObject as? AppAudioTarget { select(app) }
        }
    }
}
#endif
