import AudioToolbox
import AVFoundation
import CoreMedia
import Synchronization

/// 하나의 직렬 캡처 콜백만 append한다. 소유자는 탭/엔진을 멈추고 마지막 콜백까지 끝난 뒤
/// finish를 호출하거나 소유권을 놓는다. 다른 스레드는 캡처 중 duration과 failure만 읽는다.
nonisolated final class MeetingRecordingWriter: @unchecked Sendable {
    let format: AVAudioFormat
    private let url: URL
    private var file: ExtAudioFileRef?
    private let frames = Atomic<Int64>(0)
    private let firstError = Atomic<OSStatus>(noErr)
    private let onFirstError: (@Sendable (OSStatus) -> Void)?

    static func errorMessage(for status: OSStatus) -> String {
        WriterError.write(status).localizedDescription
    }

    var failure: String? {
        let code = firstError.load(ordering: .relaxed)
        return code == noErr ? nil : Self.errorMessage(for: code)
    }

    var duration: CMTime {
        let count = frames.load(ordering: .relaxed)
        if let scale = CMTimeScale(exactly: format.sampleRate) {
            return CMTime(value: count, timescale: scale)
        }
        return CMTime(seconds: Double(count) / format.sampleRate, preferredTimescale: 1_000_000_000)
    }

    init(url: URL, format: AVAudioFormat, onFirstError: (@Sendable (OSStatus) -> Void)? = nil) throws {
        guard format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
            throw WriterError.open(kAudio_ParamError)
        }
        self.url = url
        self.format = format
        self.onFirstError = onFirstError
        let bytesPerFrame = UInt32(MemoryLayout<Int16>.size) * format.channelCount
        var destination = AudioStreamBasicDescription(mSampleRate: format.sampleRate,
                                                      mFormatID: kAudioFormatLinearPCM,
                                                      mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                                      mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1,
                                                      mBytesPerFrame: bytesPerFrame, mChannelsPerFrame: format.channelCount,
                                                      mBitsPerChannel: 16, mReserved: 0)
        var created: ExtAudioFileRef?
        let status = ExtAudioFileCreateWithURL(url as CFURL, kAudioFileCAFType, &destination,
                                               format.channelLayout?.layout, 0, &created)
        guard status == noErr, let created else { throw WriterError.open(status) }
        do {
            let configured = ExtAudioFileSetProperty(created, kExtAudioFileProperty_ClientDataFormat,
                                                     UInt32(MemoryLayout<AudioStreamBasicDescription>.size), format.streamDescription)
            guard configured == noErr else { throw WriterError.open(configured) }
            // Core Audio의 비동기 링 버퍼 할당은 실시간 콜백 밖에서 끝낸다.
            let primed = ExtAudioFileWriteAsync(created, 0, nil)
            guard primed == noErr else { throw WriterError.open(primed) }
            file = created
        } catch {
            ExtAudioFileDispose(created)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func recordError(_ status: OSStatus) {
        if firstError.compareExchange(expected: noErr, desired: status, ordering: .relaxed).exchanged {
            onFirstError?(status)
        }
    }

    func rejectInput() {
        recordError(kAudio_ParamError)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let file, firstError.load(ordering: .relaxed) == noErr else { return }
        let count = buffer.frameLength
        guard count > 0 else { return }
        guard buffer.format == format else {
            recordError(kAudio_ParamError)
            return
        }
        let status = ExtAudioFileWriteAsync(file, count, buffer.audioBufferList)
        if status == noErr {
            frames.wrappingAdd(Int64(count), ordering: .relaxed)
        } else {
            recordError(status)
        }
    }

    func finish() throws -> CMTime {
        guard let file else { throw WriterError.closed }
        self.file = nil
        // Dispose는 비동기 쓰기를 플러시한다. 마지막 쓰기 뒤에 난 지연 오류도 놓치지 않는다.
        let closeStatus = ExtAudioFileDispose(file)
        let writeStatus = firstError.load(ordering: .relaxed)
        guard writeStatus == noErr else { throw WriterError.write(writeStatus) }
        guard closeStatus == noErr else { throw WriterError.write(closeStatus) }
        let count = frames.load(ordering: .relaxed)
        guard count > 0 else { return .zero }
        guard let saved = try? AVAudioFile(forReading: url), saved.length == count else { throw WriterError.incomplete }
        return duration
    }

    deinit {
        if let file { ExtAudioFileDispose(file) }
    }

    private enum WriterError: LocalizedError {
        case open(OSStatus), write(OSStatus), incomplete, closed

        var errorDescription: String? {
            switch self {
            case .open(let code): "녹음 파일을 열 수 없습니다. (\(code))"
            case .write(let code): "녹음 파일을 끝까지 쓸 수 없습니다. (\(code))"
            case .incomplete: "녹음 파일이 온전히 저장되지 않았습니다."
            case .closed: "이미 닫힌 녹음 파일입니다."
            }
        }
    }
}
