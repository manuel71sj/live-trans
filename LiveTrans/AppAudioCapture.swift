#if os(macOS)
import AppKit
import AVFoundation
import CoreAudio
import Synchronization

struct AppAudioTarget: Identifiable, Equatable {
    let id: String
    let name: String

    @MainActor static func available() -> [Self] {
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app -> Self? in
            guard app.activationPolicy == .regular, !app.isTerminated,
                  let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                  seen.insert(id).inserted else { return nil }
            return Self(id: id, name: app.localizedName ?? id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @MainActor fileprivate var runningApplications: [NSRunningApplication] {
        guard id != Bundle.main.bundleIdentifier else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
    }
}

@MainActor
final class AppAudioCapture {
    enum State: Equatable { case waitingForSound, receiving, interrupted, outputChanged, appClosed }

    private let target: AppAudioTarget
    // 번들 ID가 같아도 종료 후 재실행한 앱은 기존 세션의 대상이 아니다.
    private let launches: [NSRunningApplication]
    private var output = AudioDeviceID(kAudioObjectUnknown)
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioDeviceID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var activity: Activity?

    init(target: AppAudioTarget) {
        self.target = target
        launches = target.runningApplications
    }

    isolated deinit { stop() }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        stop()
        guard launches.contains(where: { !$0.isTerminated }) else { throw CaptureError.appClosed }
        output = try Self.defaultOutput()
        guard output != kAudioObjectUnknown else { throw CaptureError.noOutput }

        let description = CATapDescription()
        description.bundleIDs = [target.id]
        description.isExclusive = false
        description.isPrivate = true
        description.isMixdown = true
        description.isMono = true
        description.isProcessRestoreEnabled = false
        description.muteBehavior = .unmuted

        do {
            try Self.check(AudioHardwareCreateProcessTap(description, &tap), "앱 오디오 탭 생성")
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "LiveTrans — \(target.name)",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]]
            ]
            try Self.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), "앱 오디오 장치 생성")
            // IOProc에 전달되는 것은 원본 출력 장치가 아니라 이 aggregate 입력 스트림의 PCM이다.
            var stream = AudioStreamID(kAudioObjectUnknown)
            try Self.read(kAudioDevicePropertyStreams, of: device, scope: kAudioObjectPropertyScopeInput, into: &stream)
            var asbd = AudioStreamBasicDescription()
            try Self.read(kAudioStreamPropertyVirtualFormat, of: stream, into: &asbd)
            guard let format = AVAudioFormat(streamDescription: &asbd), format.channelCount == 1,
                  format.commonFormat == .pcmFormatFloat32, asbd.mBytesPerFrame == MemoryLayout<Float>.size
            else { throw CaptureError.unsupportedFormat }

            let activity = Activity()
            let queue = DispatchQueue(label: "LiveTrans.app-audio", qos: .userInitiated)
            try Self.check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, queue,
                Self.inputBlock(format: format, activity: activity, onBuffer: onBuffer)), "앱 오디오 입력 연결")
            guard let ioProc else { throw CaptureError.hal("앱 오디오 입력 연결", kAudioHardwareBadObjectError) }
            try Self.check(AudioDeviceStart(device, ioProc), "앱 오디오 입력 시작")
            // 시스템 권한 대화상자를 기다린 시간은 입력 중단 시간에 포함하지 않는다.
            activity.lastBuffer.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
            self.activity = activity
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let ioProc {
            if activity != nil { AudioDeviceStop(device, ioProc) }
            AudioDeviceDestroyIOProcID(device, ioProc)
            self.ioProc = nil
        }
        if device != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(device)
            device = AudioDeviceID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
        activity = nil
    }

    func state() -> State {
        guard launches.contains(where: { !$0.isTerminated }) else { return .appClosed }
        guard let activity, let currentOutput = try? Self.defaultOutput() else { return .interrupted }
        guard currentOutput == output else { return .outputChanged }
        let now = DispatchTime.now().uptimeNanoseconds
        let lastBuffer = activity.lastBuffer.load(ordering: .relaxed)
        guard now <= lastBuffer + 2_000_000_000 else { return .interrupted }
        let lastSound = activity.lastSound.load(ordering: .relaxed)
        return lastSound != 0 && now <= lastSound + 1_000_000_000 ? .receiving : .waitingForSound
    }

    // 시간값만 공유한다. 실시간 콜백은 메인 액터나 UI 잠금을 기다리지 않는다.
    private final class Activity: Sendable {
        let lastBuffer = Atomic<UInt64>(0)
        let lastSound = Atomic<UInt64>(0)
    }

    private nonisolated static func inputBlock(
        format: AVAudioFormat, activity: Activity, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> AudioDeviceIOBlock {
        { _, input, _, _, _ in
            let source = input.pointee.mBuffers
            guard input.pointee.mNumberBuffers == 1, source.mNumberChannels == 1,
                  let data = source.mData else { return }
            let frames = source.mDataByteSize / UInt32(MemoryLayout<Float>.size)
            guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                  let channel = pcm.floatChannelData?[0] else { return }
            // HAL 메모리는 이 콜백까지만 유효하다. 분석기가 소유할 버퍼로 한 번만 복사한다.
            let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(frames))
            channel.update(from: samples.baseAddress!, count: samples.count)
            pcm.frameLength = frames
            let now = DispatchTime.now().uptimeNanoseconds
            activity.lastBuffer.store(now, ordering: .relaxed)
            if samples.contains(where: { abs($0) > 0.0001 }) {
                activity.lastSound.store(now, ordering: .relaxed)
            }
            onBuffer(pcm)
        }
    }

    private static func defaultOutput() throws -> AudioDeviceID {
        var id = AudioDeviceID(kAudioObjectUnknown)
        try read(kAudioHardwarePropertyDefaultOutputDevice, of: AudioObjectID(kAudioObjectSystemObject), into: &id)
        return id
    }

    private static func read<T: BitwiseCopyable>(
        _ selector: AudioObjectPropertySelector, of object: AudioObjectID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, into value: inout T
    ) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), "오디오 장치 정보 확인")
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status != noErr else { return }
        if status == kAudioDevicePermissionsError { throw CaptureError.permission }
        throw CaptureError.hal(operation, status)
    }

    private enum CaptureError: LocalizedError {
        case appClosed, noOutput, unsupportedFormat, permission
        case hal(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case .appClosed: "선택한 앱이 종료되었습니다. 앱을 실행한 뒤 다시 시작해 주세요."
            case .noOutput: "사용 가능한 오디오 출력 장치가 없습니다."
            case .unsupportedFormat: "선택한 앱의 오디오 입력 형식을 사용할 수 없습니다."
            case .permission: "앱 오디오를 캡처할 권한이 없습니다. 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 기록에서 LiveTrans를 허용해 주세요."
            case let .hal(operation, status): "\(operation) 실패 (Core Audio: \(status))."
            }
        }
    }
}
#endif
