import AVFoundation
import Speech

#if os(macOS)
typealias InputDeviceID = AudioDeviceID
#else
// iOS는 입력 장치를 고르지 않고 시스템 라우트를 그대로 쓴다.
typealias InputDeviceID = Never
#endif

/// 한 입력의 오디오를 SpeechAnalyzer로 전사한다.
@MainActor
final class Transcriber {
    enum Source {
        case microphone(InputDeviceID?)
        #if os(macOS)
        case app(AppAudioTarget)
        #endif
    }

    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var captureInput: CaptureInput?
    private var recordingWriter: MeetingRecordingWriter?
    private static var activeInputs = 0
    static var isRecordingAudioInput: Bool { activeInputs > 0 }
    var recordingDuration: CMTime? {
        guard let recordingWriter, recordingWriter.failure == nil else { return nil }
        return recordingWriter.duration
    }
    var recordingFailure: String? { recordingWriter?.failure }

    #if os(macOS)
    private var appAudio: AppAudioCapture?
    #endif

    /// 음성 모델을 준비하고 전사를 시작한다. 반환된 시퀀스는 [주 언어, 보조 언어?] 순서이고, 중지 후 확정 결과까지 내보내고 끝난다.
    /// secondary가 있으면 같은 오디오를 그 언어로도 함께 전사한다.
    func start(
        locale: Locale, secondary: Locale?, source: Source, recordingURL: URL? = nil,
        onRecordingFailure: (@Sendable (String) -> Void)? = nil
    ) async throws -> [some AsyncSequence<SpeechTranscriber.Result, any Error>] {
        // 신뢰도는 두 언어의 결과를 견줄 때만 쓴다. 보조 언어가 없으면 옵션도 예전 그대로 둔다.
        let attributes: Set<SpeechTranscriber.ResultAttributeOption> = secondary == nil
            ? [.audioTimeRange] : [.audioTimeRange, .transcriptionConfidence]
        let modules = [locale, secondary].compactMap { $0 }.map {
            SpeechTranscriber(
                locale: $0,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: attributes
            )
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            try await request.downloadAndInstall()
        }

        let microphone: AVAudioEngine?
        if case .microphone(let device) = source {
            // macOS HAL 입력 장치는 분석기 시작 전에 연결해야 기존 장치의 형식이 남지 않는다.
            let engine = AVAudioEngine()
            #if os(macOS)
            if let device {
                try Self.setDevice(device, of: engine.inputNode)
            }
            #endif
            microphone = engine
        } else {
            microphone = nil
        }
        let writer: MeetingRecordingWriter?
        let converter: AnalyzerInputConverter
        if let recordingWriter {
            writer = recordingWriter
            converter = AnalyzerInputConverter(analyzerFormat: recordingWriter.format)
        } else if let recordingURL {
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
                throw RecordingFormatError()
            }
            try Task.checkCancellation()
            let onFirstError: (@Sendable (OSStatus) -> Void)?
            if let onRecordingFailure {
                onFirstError = { status in
                    onRecordingFailure(MeetingRecordingWriter.errorMessage(for: status))
                }
            } else {
                onFirstError = nil
            }
            writer = try MeetingRecordingWriter(url: recordingURL, format: format, onFirstError: onFirstError)
            converter = AnalyzerInputConverter(analyzerFormat: format)
        } else {
            writer = nil
            converter = try await AnalyzerInputConverter.converter(compatibleWith: modules)
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: modules)
        let input = CaptureInput(converter: converter, continuation: continuation, writer: writer, isApp: microphone == nil)

        do {
            try await analyzer.start(inputSequence: stream)
            try Task.checkCancellation()
            MeetingRecordingPlayback.shared.stop()
            switch source {
            case .microphone:
                try startMicrophone(microphone!, input: input)
            #if os(macOS)
            case .app(let target):
                let capture = AppAudioCapture(target: target)
                try capture.start { input.receive($0) }
                appAudio = capture
            #endif
            }
        } catch {
            try? input.close(flush: false)
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }

        self.analyzer = analyzer
        self.continuation = continuation
        captureInput = input
        recordingWriter = writer
        Self.activeInputs += 1
        return modules.map(\.results)
    }

    /// 캡처의 콜백이 모두 끝난 뒤에만 보관 큐를 비우고 파일을 닫는다.
    func finishRecording() throws -> CMTime? {
        let writer = recordingWriter
        recordingWriter = nil
        return try writer?.finish()
    }

    func stop() async throws {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            #if os(iOS)
            // 세션을 돌려주지 않으면 시작할 때 멈춘 다른 앱의 소리가 중지한 뒤에도 돌아오지 않는다.
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
        #if os(macOS)
        appAudio?.stop()
        appAudio = nil
        #endif
        let continuation = self.continuation
        let analyzer = self.analyzer
        let input = captureInput
        captureInput = nil
        self.continuation = nil
        self.engine = nil
        self.analyzer = nil
        if analyzer != nil { Self.activeInputs -= 1 }
        do {
            try input?.close()
            continuation?.finish()
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            continuation?.finish()
            await analyzer?.cancelAndFinishNow()
            throw error
        }
    }

    private func startMicrophone(_ engine: AVAudioEngine, input: CaptureInput) throws {
        #if os(iOS)
        // 세션을 켜기 전에 inputNode를 건드리면 입력 형식이 무효(0 Hz)가 된다.
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record)
        try session.setActive(true)
        #endif
        Self.installTap(on: engine.inputNode, input: input)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            #if os(iOS)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            throw error
        }
        self.engine = engine
    }

    #if os(macOS)
    var appAudioState: AppAudioCapture.State? { appAudio?.state() }

    enum AppAudioEvent {
        case capture(AppAudioCapture.State)
        case conversionFailed(String)
    }

    /// 출력 장치가 바뀌면 원래 앱의 탭만 다시 열고 음성 분석기와 시간축은 그대로 둔다.
    func pollAppAudio() throws -> AppAudioEvent? {
        guard let appAudio, let input = captureInput else { return nil }
        if let failure = input.failure { return .conversionFailed(failure) }
        let state = appAudio.state()
        if state == .outputChanged {
            appAudio.stop()
            try appAudio.start { input.receive($0) }
        }
        return .capture(state)
    }
    #endif

    /// 변환·녹음은 입력 콜백과 직렬화한다. close가 돌아온 뒤에는 늦은 콜백도 파일에 쓰지 못한다.
    private nonisolated final class CaptureInput: @unchecked Sendable {
        private let lock = NSLock()
        private let converter: AnalyzerInputConverter
        private let continuation: AsyncStream<AnalyzerInput>.Continuation
        private let writer: MeetingRecordingWriter?
        private let isApp: Bool
        private var conversionFailure: String?
        private var isOpen = true

        init(converter: sending AnalyzerInputConverter, continuation: AsyncStream<AnalyzerInput>.Continuation,
             writer: MeetingRecordingWriter?, isApp: Bool) {
            self.converter = converter
            self.continuation = continuation
            self.writer = writer
            self.isApp = isApp
        }

        var failure: String? { lock.withLock { conversionFailure } }

        func receive(_ buffer: AVAudioPCMBuffer) {
            lock.withLock {
                guard isOpen, !isApp || conversionFailure == nil else { return }
                do {
                    for input in try converter.convert(buffer, at: nil) {
                        submit(input)
                    }
                } catch {
                    writer?.rejectInput()
                    if isApp { conversionFailure = error.localizedDescription }
                }
            }
        }

        func close(flush: Bool = true) throws {
            try lock.withLock {
                isOpen = false
                guard flush, conversionFailure == nil, isApp || writer != nil else { return }
                do {
                    for input in try converter.flush() { submit(input) }
                } catch {
                    writer?.rejectInput()
                    if isApp { throw error }
                }
            }
        }

        private func submit(_ input: AnalyzerInput) {
            // 분석기가 받는 변환 후 프레임 그대로 써서 문단과 재생의 시간축을 맞춘다.
            writer?.append(input.buffer)
            continuation.yield(input)
        }
    }

    #if os(macOS)
    /// 탭을 걸기 전에 지정해야 입력 형식이 그 장치 기준으로 잡힌다.
    private static func setDevice(_ device: AudioDeviceID, of node: AVAudioInputNode) throws {
        var device = device
        let status = node.withAudioUnit { unit in
            AudioUnitSetProperty(
                unit!,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &device,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
    #endif

    /// 탭 콜백은 오디오 스레드에서 불리므로 메인 액터 밖에서 만든다.
    private nonisolated static func installTap(on node: AVAudioInputNode, input: CaptureInput) {
        node.installTap(onBus: 0, bufferSize: 4096, format: node.outputFormat(forBus: 0)) { buffer, _ in
            input.receive(buffer)
        }
    }

    private struct RecordingFormatError: LocalizedError {
        var errorDescription: String? { "이 음성 입력에 사용할 녹음 형식을 준비하지 못했습니다." }
    }
}
