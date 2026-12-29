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
    #if os(macOS)
    private var appAudio: (capture: AppAudioCapture, input: AppAudioInput)?
    #endif

    /// 음성 모델을 준비하고 전사를 시작한다. 반환된 시퀀스는 [주 언어, 보조 언어?] 순서이고, 중지 후 확정 결과까지 내보내고 끝난다.
    /// secondary가 있으면 같은 오디오를 그 언어로도 함께 전사한다.
    func start(locale: Locale, secondary: Locale?, source: Source) async throws -> [some AsyncSequence<SpeechTranscriber.Result, any Error>] {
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
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: modules)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: modules)

        do {
            try await analyzer.start(inputSequence: stream)
            try Task.checkCancellation()
            switch source {
            case .microphone:
                try startMicrophone(microphone!, converter: converter, continuation: continuation)
            #if os(macOS)
            case .app(let target):
                let capture = AppAudioCapture(target: target)
                let input = AppAudioInput(converter: converter, continuation: continuation)
                try capture.start { input.receive($0) }
                appAudio = (capture, input)
            #endif
            }
        } catch {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }

        self.analyzer = analyzer
        self.continuation = continuation
        return modules.map(\.results)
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
        let appAudio = self.appAudio
        self.appAudio = nil
        appAudio?.capture.stop()
        #endif
        let continuation = self.continuation
        let analyzer = self.analyzer
        self.continuation = nil
        defer {
            self.engine = nil
            self.analyzer = nil
        }
        do {
            #if os(macOS)
            try appAudio?.input.flush()
            #endif
            continuation?.finish()
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            continuation?.finish()
            await analyzer?.cancelAndFinishNow()
            throw error
        }
    }

    private func startMicrophone(
        _ engine: AVAudioEngine,
        converter: AnalyzerInputConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) throws {
        #if os(iOS)
        // 세션을 켜기 전에 inputNode를 건드리면 입력 형식이 무효(0 Hz)가 된다.
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record)
        try session.setActive(true)
        #endif
        Self.installTap(on: engine.inputNode, converter: converter, continuation: continuation)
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
    var appAudioState: AppAudioCapture.State? { appAudio?.capture.state() }

    enum AppAudioEvent {
        case capture(AppAudioCapture.State)
        case conversionFailed(String)
    }

    /// 출력 장치가 바뀌면 원래 앱의 탭만 다시 열고 음성 분석기와 시간축은 그대로 둔다.
    func pollAppAudio() throws -> AppAudioEvent? {
        guard let appAudio else { return nil }
        if let failure = appAudio.input.failure { return .conversionFailed(failure) }
        let state = appAudio.capture.state()
        if state == .outputChanged {
            let input = appAudio.input
            appAudio.capture.stop()
            try appAudio.capture.start { input.receive($0) }
        }
        return .capture(state)
    }

    /// HAL 콜백의 변환과 세션 종료 시 남은 입력의 변환은 같은 잠금으로 직렬화한다.
    private nonisolated final class AppAudioInput: @unchecked Sendable {
        private let lock = NSLock()
        private let converter: AnalyzerInputConverter
        private let continuation: AsyncStream<AnalyzerInput>.Continuation
        private var conversionFailure: String?

        init(converter: sending AnalyzerInputConverter, continuation: AsyncStream<AnalyzerInput>.Continuation) {
            self.converter = converter
            self.continuation = continuation
        }

        var failure: String? { lock.withLock { conversionFailure } }

        func receive(_ buffer: AVAudioPCMBuffer) {
            lock.withLock {
                guard conversionFailure == nil else { return }
                do {
                    for input in try converter.convert(buffer, at: nil) {
                        continuation.yield(input)
                    }
                } catch {
                    conversionFailure = error.localizedDescription
                }
            }
        }

        func flush() throws {
            try lock.withLock {
                // 오류 전까지 큐에 넣은 입력은 분석기에 확정시킨다.
                guard conversionFailure == nil else { return }
                for input in try converter.flush() {
                    continuation.yield(input)
                }
            }
        }
    }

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
    private nonisolated static func installTap(
        on node: AVAudioInputNode,
        converter: AnalyzerInputConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) {
        node.installTap(onBus: 0, bufferSize: 4096, format: node.outputFormat(forBus: 0)) { buffer, _ in
            yieldInputs(from: buffer, converter: converter, continuation: continuation)
        }
    }

    private nonisolated static func yieldInputs(
        from buffer: AVAudioPCMBuffer,
        converter: AnalyzerInputConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) {
        guard let inputs = try? converter.convert(buffer, at: nil) else { return }
        for input in inputs {
            continuation.yield(input)
        }
    }
}
