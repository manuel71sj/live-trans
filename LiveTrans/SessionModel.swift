import AVFoundation
import CryptoKit
import Observation
import Speech

enum MeetingInputChannel: String, Codable, Sendable {
    case microphone, appAudio

    var label: String {
        switch self {
        case .microphone: "마이크"
        case .appAudio: "선택 앱 오디오"
        }
    }
}

@Observable
@MainActor
final class SessionModel {
    struct Block: Identifiable, Equatable {
        enum Stage: Equatable {
            case translating, draft, refined, original, retranslated
            case failed(String)
        }

        enum Retranslation: Equatable {
            case idle, running, failed(String)
        }

        let id = UUID()
        let language: Locale.Language
        let range: CMTimeRange
        let source: String
        /// 자동 보정과 사용자가 편집한 전사를 원전사와 따로 남긴다.
        var corrected: String?
        var edited: String?
        var draft: String?
        var refined: String?
        var retranslated: String?
        var translatedSource: String?
        var stage: Stage = .translating
        var retranslation: Retranslation = .idle
        var channel: MeetingInputChannel?
        var speakerName: String?

        var effectiveSource: String { edited ?? corrected ?? source }

        /// 수동으로 편집하거나 재번역한 내용은 다른 문단의 자동 후보정에 보내지 않는다.
        var automaticTranslation: String? { stage == .original ? source : refined ?? draft }

        var translation: String? {
            stage == .original ? effectiveSource : retranslated ?? automaticTranslation
        }

        var isTranslationOutdated: Bool {
            translatedSource.map { $0 != effectiveSource } ?? false
        }
    }

    struct Snapshot {
        let id: UUID
        let targetLanguage: Locale.Language
        let blocks: [Block]
        let notes: String
    }

    nonisolated struct ImportedParagraph: Sendable {
        let range: CMTimeRange
        let text: String
    }

    /// 확정된 전사 결과 하나. 두 언어의 결과를 시간·신뢰도로 견주기 위해 구간을 함께 둔다.
    private struct Segment {
        let text: String
        let range: CMTimeRange
        let confidence: Double
        /// 함께 들을 언어(보조)의 결과인지
        let isSecondary: Bool
    }

    /// 문단은 끊김에서 마치되, 끊김 없이 이 시간을 넘으면 확정 결과(문장) 끝에서 마친다.
    private static let batchSeconds = 60.0
    /// 이 시간 동안 새 전사 결과가 없으면 대화가 끊긴 것으로 보고 바로 번역한다.
    private static let silenceSeconds = 10.0
    /// 끊김 시점에 쌓인 원문의 말한 시간이 이보다 짧으면 번역하지 않고 다음 말과 합친다.
    private static let minFragmentSeconds = 5.0

    private(set) var sessionID: UUID?
    private(set) var blocks: [Block] = [] {
        didSet { syncCopyableSource() }
    }
    private(set) var notes = ""
    private(set) var meetingDrafts: [MeetingDraft.Kind: MeetingDraft] = [:]
    private(set) var meetingProposals: [MeetingDraft.Kind: MeetingDraft] = [:]
    private(set) var recording: MeetingRecordingEntry?
    private(set) var recordingFailure: String?
    private(set) var recordingAwaitingSave = false
    private var pendingRecording: MeetingRecordingStore.Pending?
    var isRecordingMeeting: Bool { pendingRecording != nil && isRunning && recordingFailure == nil }
    var canEditTranscript: Bool { sessionID != nil && !isRunning && !isBusy }
    private var pendingTranslations = 0
    var isFinalizingTranslations: Bool { !isRunning && pendingTranslations > 0 }

    /// 호출 시점에 문단으로 묶인 전사와 번역 상태를 값으로 반환한다.
    func snapshot() -> Snapshot? {
        guard let sessionID, let targetLanguage else { return nil }
        return Snapshot(id: sessionID, targetLanguage: targetLanguage, blocks: blocks, notes: notes)
    }

    func saveMeetingDraft(_ draft: MeetingDraft, kind: MeetingDraft.Kind, session: UUID, proposal: Bool) {
        guard sessionID == session else { return }
        if proposal {
            meetingProposals[kind] = draft
        } else {
            meetingDrafts[kind] = draft
        }
    }

    func adoptMeetingProposal(kind: MeetingDraft.Kind, session: UUID) {
        guard sessionID == session, let proposal = meetingProposals.removeValue(forKey: kind) else { return }
        meetingDrafts[kind] = proposal
    }

    func saveNotes(_ text: String, session id: UUID) {
        guard sessionID == id else { return }
        notes = text
    }

    func setSpeakerName(_ name: String?, paragraph id: UUID, session: UUID) {
        guard sessionID == session, let index = blocks.firstIndex(where: { $0.id == id }) else { return }
        blocks[index].speakerName = name
    }

    func editTranscript(_ text: String, paragraph id: UUID) {
        guard canEditTranscript, let index = blocks.firstIndex(where: { $0.id == id }),
              blocks[index].retranslation != .running else { return }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        blocks[index].edited = cleaned == (blocks[index].corrected ?? blocks[index].source) ? nil : cleaned
        blocks[index].retranslation = .idle
    }

    func retranslate(paragraph id: UUID) async {
        guard canEditTranscript, let sessionID, let targetLanguage,
              let index = blocks.firstIndex(where: { $0.id == id }) else { return }
        let block = blocks[index]
        guard block.stage != .original, block.retranslation != .running,
              block.translatedSource != block.effectiveSource else { return }
        blocks[index].retranslation = .running
        do {
            let translation = try await Translator.translate(block.effectiveSource, from: block.language, to: targetLanguage)
            guard self.sessionID == sessionID, let index = blocks.firstIndex(where: { $0.id == id }) else { return }
            blocks[index].retranslated = translation
            blocks[index].translatedSource = block.effectiveSource
            blocks[index].stage = .retranslated
            blocks[index].retranslation = .idle
        } catch {
            guard self.sessionID == sessionID, let index = blocks.firstIndex(where: { $0.id == id }) else { return }
            blocks[index].retranslation = .failed(error.localizedDescription)
        }
    }

    /// 아직 묶음으로 나가지 않은 확정 원문. 한 언어의 결과만 담는다.
    var pending: [String] { segments.map(\.text) }
    var hasPending: Bool { !segments.isEmpty }
    private(set) var pendingText = ""
    private(set) var showsLiveRow = false
    private(set) var hasCopyableSource = false
    /// 한글이 든 보조 언어의 진행 중 텍스트가 있으면 그것을, 아니면 주 언어의 것을 보인다.
    var volatile: String { Self.containsHangul(secondaryVolatile) ? secondaryVolatile : primaryVolatile }
    private(set) var status = ""
    private(set) var isRunning = false {
        didSet { syncLiveVisibility() }
    }
    private(set) var isBusy = false
    #if os(macOS)
    private(set) var runningApp: AppAudioTarget?
    private(set) var isWaitingForAppAudio = false
    private var appAudioMonitor: Task<Void, Never>?
    #endif

    private let transcriber = Transcriber()
    /// 아직 블록으로 나가지 않은 현재 문단의 확정 결과만 보관한다.
    private var segments: [Segment] = []
    /// 보조 언어 모드에서 이미 블록으로 나간 보조 언어 구간(늦게 도착한 주 언어 중복 제거용).
    private var flushedSecondaryRanges: [(range: CMTimeRange, confidence: Double)] = []
    private var primaryVolatile = "" {
        didSet { syncLiveVisibility() }
    }
    private var secondaryVolatile = "" {
        didSet { syncLiveVisibility() }
    }
    private var resultsTasks: [Task<Void, Never>] = []
    /// 앞 문단의 1차 번역. 값은 1차 번역이고, 실패하면 nil.
    private var translationTask: Task<String?, Never>?
    private var refineTask: Task<Void, Never>?
    private var silenceTask: Task<Void, Never>?
    /// 분석기를 교체해도 세션의 상대 시간은 앞선 입력에서 이어진다.
    private var captureOffset: CMTime = .zero
    private var captureEnd: CMTime = .zero
    private var pendingStart: CMTime? { segments.first?.range.start }
    private var pendingEnd: CMTime { segments.reduce(.zero) { max($0, $1.range.end) } }
    private var sourceLanguage: Locale.Language?
    private var captureChannel: MeetingInputChannel?
    /// 장치를 바꿀 때 같은 언어로 다시 시작하기 위해 둔다.
    private var locale: Locale?
    private var secondaryLocale: Locale?
    private var targetLanguage: Locale.Language?

    /// 검증을 마친 파일 문단은 라이브 입력과 공유하지 않는 모델에서 한 번만 시작한다.
    func startImported(paragraphs: some Sequence<ImportedParagraph>, source: Locale.Language, target: Locale.Language) {
        precondition(sessionID == nil)
        let id = UUID()
        sessionID = id
        targetLanguage = target
        let isOriginal = source.languageCode == target.languageCode
        blocks.reserveCapacity(paragraphs.underestimatedCount)
        var items: [(id: UUID, text: String)] = []
        if !isOriginal {
            items.reserveCapacity(paragraphs.underestimatedCount)
        }
        for paragraph in paragraphs {
            let start = paragraph.range.start
            let block = Block(
                language: source,
                range: paragraph.range,
                source: paragraph.text,
                stage: isOriginal ? .original : .translating,
                channel: nil
            )
            let position = blocks.last.map { start < $0.range.start } == true
                ? blocks.firstIndex { start < $0.range.start } ?? blocks.endIndex : blocks.endIndex
            blocks.insert(block, at: position)
            if !isOriginal {
                items.append((id: block.id, text: paragraph.text))
            }
        }
        guard !isOriginal, !items.isEmpty else { return }
        pendingTranslations = items.count
        let texts = items.map(\.text)
        translationTask = Task<String?, Never> {
            defer { if self.sessionID == id { pendingTranslations = 0 } }
            await Translator.translateSequentially(texts, from: source, to: target) { [weak self] offset, outcome in
                guard let self, self.sessionID == id, !Task.isCancelled else { return }
                let item = items[offset]
                pendingTranslations -= 1
                let index: Int? = if blocks.indices.contains(offset), blocks[offset].id == item.id {
                    offset
                } else {
                    blocks.firstIndex { $0.id == item.id }
                }
                guard let index else { return }
                switch outcome {
                case .success(let draft):
                    blocks[index].draft = draft
                    if blocks[index].stage != .retranslated {
                        blocks[index].translatedSource = item.text
                        blocks[index].stage = .draft
                    }
                case .failure(let error):
                    if blocks[index].stage != .retranslated {
                        blocks[index].stage = .failed(error.localizedDescription)
                    }
                }
            }
            return nil
        }
    }

    func cancelImportedTranslation() {
        sessionID = nil
        translationTask?.cancel()
        translationTask = nil
        pendingTranslations = 0
    }

    /// 마이크 장치가 nil이면 시스템 기본 입력을 쓴다. 보조 언어가 있으면 같은 입력으로 함께 받아 적는다.
    func start(locale: Locale, secondary: Locale?, target: Locale.Language, source: Transcriber.Source, record: Bool) async {
        guard !isBusy, !isRunning else { return }
        isBusy = true
        defer { isBusy = false }

        if case .microphone = source, !(await AVAudioApplication.requestRecordPermission()) {
            #if os(macOS)
            status = "마이크 권한이 없습니다. 시스템 설정 > 개인정보 보호 및 보안 > 마이크에서 허용해 주세요."
            #else
            status = "마이크 권한이 없습니다. 설정 > 개인정보 보호 및 보안 > 마이크에서 허용해 주세요."
            #endif
            return
        }
        await openInput(locale: locale, secondary: secondary, target: target, source: source, newSession: true, record: record)
    }

    private func openInput(
        locale: Locale, secondary: Locale?, target: Locale.Language, source: Transcriber.Source,
        newSession: Bool, record: Bool = false
    ) async {
        status = "음성 모델 준비 중…"
        let nextSession = newSession ? UUID() : nil
        let resumeAt = newSession ? .zero : (transcriber.recordingDuration ?? captureEnd)
        var stagedRecording: MeetingRecordingStore.Pending?
        do {
            try Task.checkCancellation()
            if record, let nextSession {
                stagedRecording = try await MeetingRecordingStore.local.makePending(id: nextSession)
            }
            let failureSession = nextSession ?? sessionID
            let failureHandler: (@Sendable (String) -> Void)?
            if stagedRecording != nil {
                failureHandler = { [weak self] failure in
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionID == failureSession, self.pendingRecording != nil else { return }
                        self.recordingFailure = "녹음이 중단되었습니다. 전사는 계속됩니다. \(failure)"
                    }
                }
            } else {
                failureHandler = nil
            }
            let results = try await transcriber.start(
                locale: locale, secondary: secondary, source: source,
                recordingURL: stagedRecording?.audioURL,
                onRecordingFailure: failureHandler
            )
            if Task.isCancelled {
                try? await transcriber.stop()
                throw CancellationError()
            }
            if let nextSession {
                translationTask?.cancel()
                refineTask?.cancel()
                translationTask = nil
                refineTask = nil
                pendingTranslations = 0
                sessionID = nextSession
                recording = nil
                recordingFailure = nil
                recordingAwaitingSave = false
                pendingRecording = stagedRecording
                blocks = []
                notes = ""
                meetingDrafts = [:]
                meetingProposals = [:]
                captureEnd = .zero
            }
            self.locale = locale
            secondaryLocale = secondary
            sourceLanguage = locale.language
            switch source {
            case .microphone: captureChannel = .microphone
            #if os(macOS)
            case .app: captureChannel = .appAudio
            #endif
            }
            targetLanguage = target
            captureOffset = resumeAt
            segments = []
            flushedSecondaryRanges = []
            syncPendingState()
            primaryVolatile = ""
            secondaryVolatile = ""
            status = ""
            isRunning = true
            #if os(macOS)
            if case .app(let app) = source {
                runningApp = app
                isWaitingForAppAudio = true
                monitorAppAudio(app)
            }
            #endif
            resultsTasks = results.enumerated().map { index, sequence in
                Task { [weak self] in
                    do {
                        for try await result in sequence {
                            guard !Task.isCancelled, let self else { break }
                            receive(result, isSecondary: index == 1)
                            restartSilenceTimer()
                        }
                    } catch {
                        self?.status = error.localizedDescription
                    }
                }
            }
        } catch {
            if let stagedRecording {
                _ = try? transcriber.finishRecording()
                await MeetingRecordingStore.local.discard(stagedRecording)
            }
            status = error is CancellationError ? "" : error.localizedDescription
            if !newSession { await saveRecording() }
        }
    }

    #if os(macOS)
    /// 입력만 다시 열고 같은 회의의 문단과 시간축을 유지한다.
    func switchInput(to inputDevice: AudioDeviceID?) async {
        guard !isBusy, isRunning, runningApp == nil, let locale, let targetLanguage else { return }
        isBusy = true
        defer { isBusy = false }
        await finishCapture()
        await openInput(locale: locale, secondary: secondaryLocale, target: targetLanguage, source: .microphone(inputDevice), newSession: false)
    }

    private func monitorAppAudio(_ app: AppAudioTarget) {
        appAudioMonitor = Task { [weak self] in
            let appClosed = "\(app.name) 앱이 종료되어 듣기를 중지했습니다."
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self else { return }
                let event: Transcriber.AppAudioEvent
                do {
                    guard let current = try transcriber.pollAppAudio() else { return }
                    event = current
                } catch {
                    let notice = transcriber.appAudioState == .appClosed ? appClosed
                        : "출력 장치가 바뀐 뒤 \(app.name) 오디오에 다시 연결하지 못했습니다. \(error.localizedDescription)"
                    await stopCapture(appAudioNotice: notice)
                    return
                }
                guard case .capture(let state) = event else {
                    if case .conversionFailed(let error) = event {
                        await stopCapture(appAudioNotice: "\(app.name) 오디오를 전사 형식으로 바꾸지 못했습니다. \(error)")
                    }
                    return
                }
                switch state {
                case .waitingForSound, .receiving:
                    let waiting = state == .waitingForSound
                    if isWaitingForAppAudio != waiting { isWaitingForAppAudio = waiting }
                case .outputChanged:
                    isWaitingForAppAudio = true
                    status = "출력 장치가 바뀌어 \(app.name) 오디오에 다시 연결했습니다."
                case .appClosed:
                    await stopCapture(appAudioNotice: appClosed)
                    return
                case .interrupted:
                    await stopCapture(appAudioNotice: "\(app.name) 오디오 입력이 끊겨 듣기를 중지했습니다.")
                    return
                }
            }
        }
    }
    #endif

    func stop() async {
        await stopCapture()
    }

    private func stopCapture(appAudioNotice: String? = nil) async {
        guard !isBusy, isRunning else { return }
        isBusy = true
        defer { isBusy = false }
        #if os(macOS)
        // 직접 중지할 때 감시를 먼저 끊되, 감시에서 중지를 시작했다면 결과 확정 작업을 취소하지 않는다.
        if appAudioNotice == nil { appAudioMonitor?.cancel() }
        appAudioMonitor = nil
        #endif
        // 결과 확정에서 오류가 나면 중지 안내보다 먼저 보여 준다.
        if let appAudioNotice { status = appAudioNotice }
        await finishCapture()
        await saveRecording()
    }

    func refreshRecording() async {
        guard let id = sessionID else { return }
        let store = MeetingRecordingStore.local
        let match = try? await store.entry(id: id)
        let stillWaiting = if match == nil, recordingAwaitingSave { await store.isWaiting(id: id) } else { false }
        guard sessionID == id else { return }
        recording = match
        recordingAwaitingSave = stillWaiting
    }

    private func saveRecording() async {
        guard let pendingRecording else { return }
        self.pendingRecording = nil
        defer { recordingFailure = nil }
        let duration: CMTime
        do {
            guard let written = try transcriber.finishRecording(), written > .zero else {
                await MeetingRecordingStore.local.discard(pendingRecording)
                addRecordingNotice("보관할 녹음이 없습니다.")
                return
            }
            duration = written
        } catch {
            await MeetingRecordingStore.local.discard(pendingRecording)
            addRecordingNotice("녹음을 보관하지 못했습니다. \(error.localizedDescription)")
            return
        }
        do {
            recording = try await MeetingRecordingStore.local.publish(pendingRecording, duration: duration.seconds)
        } catch {
            recordingAwaitingSave = true
        }
    }

    private func addRecordingNotice(_ message: String) {
        status = status.isEmpty ? message : "\(status) \(message)"
    }

    private func finishCapture() async {
        do {
            try await transcriber.stop()
        } catch {
            for task in resultsTasks { task.cancel() }
            status = error.localizedDescription
        }
        for task in resultsTasks {
            await task.value
        }
        resultsTasks = []
        silenceTask?.cancel()
        silenceTask = nil
        flushPending()
        flushedSecondaryRanges.removeAll(keepingCapacity: false)
        primaryVolatile = ""
        secondaryVolatile = ""
        #if os(macOS)
        runningApp = nil
        isWaitingForAppAudio = false
        #endif
        isRunning = false
    }

    private func receive(_ result: SpeechTranscriber.Result, isSecondary: Bool) {
        let range = CMTimeRange(start: captureOffset + result.range.start, duration: result.range.duration)
        captureEnd = max(captureEnd, range.end)
        let text = String(result.text.characters)
        if result.isFinal {
            if isSecondary { secondaryVolatile = "" } else { primaryVolatile = "" }
            acceptFinal(Segment(text: text, range: range,
                                confidence: secondaryLocale == nil ? 0 : Self.averageConfidence(of: result.text),
                                isSecondary: isSecondary))
        } else {
            if isSecondary { secondaryVolatile = text } else { primaryVolatile = text }
        }
    }

    /// 한국어 결과는 한글이 있어야 하며, 시간의 절반 이상이 더 높은 신뢰도의 한국어와 겹치는 일본어 조각만 버린다.
    private func acceptFinal(_ segment: Segment) {
        if segment.isSecondary {
            guard Self.containsHangul(segment.text) else { return }
            // 이미 블록으로 나간 일본어는 지울 수 없으므로 아직 나가지 않은 것만 본다.
            segments.removeAll {
                !$0.isSecondary && Self.mostlyOverlaps($0.range, segment.range) && $0.confidence < segment.confidence
            }
        } else if secondaryLocale != nil {
            let shadowedByPending = segments.contains {
                $0.isSecondary && Self.mostlyOverlaps(segment.range, $0.range) && $0.confidence > segment.confidence
            }
            let shadowedByFlushed = !shadowedByPending && flushedSecondaryRanges.reversed().contains {
                Self.mostlyOverlaps(segment.range, $0.range) && $0.confidence > segment.confidence
            }
            if shadowedByPending || shadowedByFlushed { return }
        }
        appendFinal(segment)
    }

    /// 아직 번역하지 않은 조각에 늦은 발화를 시간순으로 끼우고, 언어가 바뀐 곳에서 문단을 끊는다.
    private func appendFinal(_ segment: Segment) {
        let splitsLanguage = segments.first.map { $0.isSecondary != segment.isSecondary } ?? false
        if let last = segments.last, segment.range.start < last.range.start,
           let index = segments.firstIndex(where: { segment.range.start < $0.range.start }) {
            segments.insert(segment, at: index)
        } else {
            segments.append(segment)
        }
        if splitsLanguage {
            while let first = segments.first,
                  let boundary = segments.firstIndex(where: { $0.isSecondary != first.isSecondary }) {
                flushPending(before: boundary)
            }
        }
        if let start = pendingStart, (pendingEnd - start).seconds >= Self.batchSeconds {
            flushPending()
        } else {
            syncPendingState()
        }
    }

    /// 일본어 구간 japanese의 절반 이상이 korean과 겹치는지. 끝만 맞닿은 일본어 문장이 통째로 지워지지 않게 한다(실측).
    private static func mostlyOverlaps(_ japanese: CMTimeRange, _ korean: CMTimeRange) -> Bool {
        let overlap = (min(japanese.end, korean.end) - max(japanese.start, korean.start)).seconds
        return overlap > 0 && overlap >= japanese.duration.seconds / 2
    }

    /// transcriptionConfidence가 붙은 run의 단순 평균. 없으면 0.
    private static func averageConfidence(of text: AttributedString) -> Double {
        var sum = 0.0
        var count = 0
        for (value, _) in text.runs[\.transcriptionConfidence] {
            if let value {
                sum += value
                count += 1
            }
        }
        return count == 0 ? 0 : sum / Double(count)
    }

    /// 한글 자모·호환 자모·음절 문자가 하나라도 있는지
    static func containsHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x1100...0x11FF).contains($0.value) || (0x3130...0x318F).contains($0.value) || (0xAC00...0xD7A3).contains($0.value)
        }
    }

    /// 새 결과가 올 때마다 다시 걸어, 10초 동안 결과가 없으면 쌓인 원문을 바로 번역한다.
    /// 쌓인 원문이 5초 미만으로 짧으면 맥락이 부족하므로 남겨 두고 다음 말과 합친다.
    private func restartSilenceTimer() {
        silenceTask?.cancel()
        silenceTask = Task {
            try? await Task.sleep(for: .seconds(Self.silenceSeconds))
            guard !Task.isCancelled, let pendingStart else { return }
            guard (pendingEnd - pendingStart).seconds >= Self.minFragmentSeconds else { return }
            flushPending()
        }
    }

    /// 남은 확정 원문을 한 블록으로 내보내고 (전사 보정 →) 1차 번역 → 후보정 순으로 처리한다. 후보정이 실패하면 1차 번역을 그대로 둔다.
    private func flushPending(before endIndex: Int? = nil) {
        guard let start = pendingStart, let sessionID, let sourceLanguage, let targetLanguage else { return }
        guard let language = segments[0].isSecondary ? secondaryLocale?.language : sourceLanguage else { return }
        let count = endIndex ?? segments.count
        let paragraph = segments[..<count]
        let text = paragraph.lazy.map(\.text).joined(separator: " ")
        let end = paragraph.reduce(start) { max($0, $1.range.end) }
        let range = CMTimeRange(start: start, end: end)
        if secondaryLocale != nil {
            for segment in paragraph where segment.isSecondary {
                flushedSecondaryRanges.append((range: segment.range, confidence: segment.confidence))
            }
        }
        if count == segments.count {
            segments.removeAll(keepingCapacity: true)
        } else {
            segments.removeFirst(count)
        }
        syncPendingState()
        appendBlock(text, range: range, language: language, targetLanguage: targetLanguage, sessionID: sessionID, fromSpeech: true)
    }

    private func syncPendingState() {
        let nextText = segments.isEmpty ? "" : segments.lazy.map(\.text).joined(separator: " ")
        if pendingText != nextText { pendingText = nextText }
        syncLiveVisibility()
        syncCopyableSource()
    }

    private func syncLiveVisibility() {
        let next = isRunning || !segments.isEmpty || !volatile.isEmpty
        if showsLiveRow != next { showsLiveRow = next }
    }

    private func syncCopyableSource() {
        let next = blocks.count + (segments.isEmpty ? 0 : 1) >= 2
            || blocks.first.map { !$0.source.isEmpty } == true
            || !pendingText.isEmpty
        if hasCopyableSource != next { hasCopyableSource = next }
    }

    private func appendBlock(_ text: String, range: CMTimeRange, language: Locale.Language,
                             targetLanguage: Locale.Language, sessionID: UUID, fromSpeech: Bool) {
        let start = range.start
        let isOriginal = language.languageCode == targetLanguage.languageCode
        let block = Block(language: language, range: range, source: text, stage: isOriginal ? .original : .translating,
                          channel: fromSpeech ? captureChannel : nil)
        let position = blocks.last.map { start < $0.range.start } == true
            ? blocks.firstIndex { start < $0.range.start } ?? blocks.endIndex : blocks.endIndex
        blocks.insert(block, at: position)
        guard !isOriginal else { return }
        pendingTranslations += 1

        // 대다수 문단은 제자리에 있다. 늦은 다른 언어 결과가 앞에 들어온 경우에만 ID를 다시 찾는다.
        func currentIndex() -> Int? {
            guard self.sessionID == sessionID, !Task.isCancelled else { return nil }
            if blocks[position].id == block.id { return position }
            return blocks[position...].firstIndex { $0.id == block.id }
        }

        // 1차 번역은 앞 문단의 1차 번역만 기다리고, 후보정은 앞 문단의 후보정을 기다린다.
        // 외부 모델이 느려도 다음 문단의 1차 번역이 밀리지 않는다.
        let previousTranslation = translationTask
        let translation = Task<String?, Never> {
            defer { if !fromSpeech, self.sessionID == sessionID { pendingTranslations -= 1 } }
            _ = await previousTranslation?.value
            guard let startIndex = currentIndex() else { return nil }
            // 전사 보정에 실패하면 원전사 그대로 번역한다.
            var source = text
            if fromSpeech, UserDefaults.standard.bool(forKey: SettingsKey.correctEnabled) {
                let context = startIndex > 0 ? blocks[startIndex - 1] : nil
                let corrected = try? await Translator.correct(
                    source: text,
                    previous: context.map { $0.corrected ?? $0.source },
                    language: language,
                    glossary: Glossary.currentEntries(),
                    settings: RefineSettings.current(.correct)
                )
                guard let index = currentIndex() else { return nil }
                if let corrected, !corrected.isEmpty {
                    blocks[index].corrected = corrected
                    source = corrected
                }
            }
            do {
                let draft = try await Translator.translate(source, from: language, to: targetLanguage)
                guard let index = currentIndex() else { return nil }
                blocks[index].draft = draft
                if blocks[index].stage != .retranslated {
                    blocks[index].translatedSource = source
                    blocks[index].stage = .draft
                }
                return draft
            } catch {
                if let index = currentIndex(), blocks[index].stage != .retranslated {
                    blocks[index].stage = .failed(error.localizedDescription)
                }
                return nil
            }
        }
        translationTask = translation
        guard fromSpeech else { return }

        let previousRefine = refineTask
        refineTask = Task {
            defer { if self.sessionID == sessionID { pendingTranslations -= 1 } }
            await previousRefine?.value
            guard let draft = await translation.value, let index = currentIndex() else { return }
            let context = index > 0 ? blocks[index - 1] : nil
            let refined = try? await Translator.refine(
                source: blocks[index].corrected ?? text,
                draft: draft,
                previous: context.map { ($0.corrected ?? $0.source, $0.automaticTranslation ?? "") },
                target: targetLanguage,
                glossary: Glossary.currentEntries(),
                settings: RefineSettings.current()
            )
            if let index = currentIndex(), let refined, !refined.isEmpty {
                blocks[index].refined = refined
                if blocks[index].stage != .retranslated { blocks[index].stage = .refined }
            }
        }
    }
}

@MainActor
enum MeetingFileImports {
    enum Kind: Identifiable {
        case subtitle, audio
        var id: Self { self }
    }

    private struct Key: Hashable {
        let signature: SHA256.Digest
        let kind: Kind
    }

    private static var signatures: Set<Key> = []

    static func contains(_ signature: SHA256.Digest, kind: Kind) -> Bool {
        signatures.contains(Key(signature: signature, kind: kind))
    }

    static func insert(_ signature: SHA256.Digest, kind: Kind) -> Bool {
        signatures.insert(Key(signature: signature, kind: kind)).inserted
    }
}
