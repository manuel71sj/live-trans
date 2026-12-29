import AVFoundation
import Observation

/// 다른 창에서 캡처하거나 삭제할 때도 실제 출력은 동기적으로 하나만 관리한다.
@Observable
@MainActor
final class MeetingRecordingPlayback {
    static let shared = MeetingRecordingPlayback()

    @ObservationIgnored private weak var player: AVAudioPlayer?
    @ObservationIgnored private var activeRecordingID: UUID?
    private var unavailable: Set<UUID> = []

    func isUnavailable(_ id: UUID) -> Bool { unavailable.contains(id) }

    func play(_ requested: AVAudioPlayer, recordingID: UUID, at position: TimeInterval) throws {
        guard !isUnavailable(recordingID) else { throw PlaybackError.missing }
        guard !Transcriber.isRecordingAudioInput else { throw PlaybackError.capturing }
        stop()
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try session.setActive(true)
        #endif
        player = requested
        activeRecordingID = recordingID
        requested.currentTime = position
        if !requested.play() {
            stop()
            throw PlaybackError.unavailable
        }
    }

    func stop(_ requested: AVAudioPlayer) {
        if requested === player { stop() }
    }

    func stop() {
        guard activeRecordingID != nil else { return }
        player?.stop()
        player = nil
        activeRecordingID = nil
        #if os(iOS)
        if !Transcriber.isRecordingAudioInput {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    func beginDeletion(_ id: UUID) -> Bool {
        guard unavailable.insert(id).inserted else { return false }
        if activeRecordingID == id { stop() }
        return true
    }

    func cancelDeletion(_ id: UUID) {
        unavailable.remove(id)
    }

    private enum PlaybackError: LocalizedError {
        case missing, capturing, unavailable

        var errorDescription: String? {
            switch self {
            case .missing: "이 녹음이 삭제되었거나 삭제 중입니다."
            case .capturing: "전사 중에는 녹음을 재생할 수 없습니다. 전사를 중지한 뒤 다시 시도하세요."
            case .unavailable: "오디오 재생을 시작할 수 없습니다."
            }
        }
    }
}
