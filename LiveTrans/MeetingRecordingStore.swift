import AVFoundation
import Darwin
import Foundation

nonisolated struct MeetingRecordingEntry: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let savedAt: Date
    let duration: Double
}

actor MeetingRecordingStore {
    static let local = MeetingRecordingStore(directory: URL.applicationSupportDirectory
        .appending(path: "LiveTrans/MeetingRecordings", directoryHint: .isDirectory))
    private static let processStamp = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    nonisolated struct Pending: Sendable {
        let id: UUID
        let audioURL: URL

        fileprivate init(id: UUID, audioURL: URL) {
            self.id = id
            self.audioURL = audioURL
        }
    }

    private let directory: URL
    private let audioName = "audio.caf"
    private let manifestName = "manifest.json"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var needsRecovery = true
    private var finished: [UUID: (Pending, MeetingRecordingEntry)] = [:]
    private var adoptingTranscripts: Set<UUID> = []

    init(directory: URL) {
        self.directory = directory
    }

    func makePending(id: UUID) throws -> Pending {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        if try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = directory
            try excluded.setResourceValues(values)
        }
        #endif
        recoverInterruptedRecordings()
        guard !FileManager.default.fileExists(atPath: package(id).path) else { throw StoreError.alreadySaved }
        let temporary = stagingDirectory(".pending", id: id)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        return Pending(id: id, audioURL: temporary.appending(path: audioName, directoryHint: .notDirectory))
    }

    /// 호출자는 writer를 성공적으로 닫은 뒤에만 공개한다.
    func publish(_ pending: Pending, duration: Double) throws -> MeetingRecordingEntry {
        guard duration.isFinite, duration > 0 else { throw StoreError.invalidRecording }
        let entry = MeetingRecordingEntry(id: pending.id, savedAt: .now, duration: duration)
        finished[entry.id] = (pending, entry)
        try publishFinished(pending, entry: entry)
        return entry
    }

    func waitingRecordings() -> [MeetingRecordingEntry] {
        recoverInterruptedRecordings()
        return finished.values.map(\.1).sorted { $0.savedAt > $1.savedAt }
    }

    func isWaiting(id: UUID) -> Bool { finished[id] != nil }

    func deleteWaiting(id: UUID) throws {
        guard let (pending, _) = finished[id] else { return }
        try FileManager.default.removeItem(at: pending.audioURL)
        finished.removeValue(forKey: id)
        discard(pending)
    }

    func retryFinishedRecordings() throws {
        recoverInterruptedRecordings()
        var failure: (any Error)?
        for (pending, entry) in finished.values {
            do { try publishFinished(pending, entry: entry) }
            catch { if failure == nil { failure = error } }
        }
        if let failure { throw failure }
    }

    private func publishFinished(_ pending: Pending, entry: MeetingRecordingEntry) throws {
        var temporary = pending.audioURL.deletingLastPathComponent()
        if temporary.lastPathComponent.hasPrefix(".pending-") {
            let ready = stagingDirectory(".ready", id: entry.id)
            try moveExclusively(temporary, to: ready)
            temporary = ready
            finished[entry.id] = (Pending(id: entry.id, audioURL: ready.appending(path: audioName)), entry)
        }
        let manifest = temporary.appending(path: manifestName)
        try encoder.encode(entry).write(to: manifest, options: .atomic)
        try moveExclusively(temporary, to: package(entry.id))
        finished.removeValue(forKey: entry.id)
    }

    private func recoverInterruptedRecordings() {
        guard needsRecovery, let staged = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        needsRecovery = false
        for url in staged {
            let parts = url.lastPathComponent.split(separator: "-", maxSplits: 3)
            guard parts.count == 4, parts[0] == ".pending" || parts[0] == ".ready",
                  let owner = Int32(parts[1]), owner > 0, let id = UUID(uuidString: String(parts[3])),
                  parts[2] != Self.processStamp else { continue }
            if owner != getpid(), !(kill(owner, 0) == -1 && errno == ESRCH) {
                // 일시적으로 점유된 PID일 수 있으므로 다음 이력 로드에서 다시 본다.
                needsRecovery = true
                continue
            }
            let pending = Pending(id: id, audioURL: url.appending(path: audioName))
            if parts[0] == ".ready" {
                if FileManager.default.fileExists(atPath: pending.audioURL.path),
                   let entry = try? recoverEntry(id: id, audio: pending.audioURL), entry.duration > 0 {
                    finished[id] = (pending, entry)
                }
            } else {
                discard(pending)
            }
        }
    }

    func discard(_ pending: Pending) {
        try? FileManager.default.removeItem(at: pending.audioURL.deletingLastPathComponent())
    }

    func list() throws -> [MeetingRecordingEntry] {
        recoverInterruptedRecordings()
        let packages: [URL]
        do {
            packages = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                   options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return packages.compactMap { url -> MeetingRecordingEntry? in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            return try? entry(id: id)
        }.sorted { $0.savedAt != $1.savedAt ? $0.savedAt > $1.savedAt : $0.id.uuidString < $1.id.uuidString }
    }

    func entry(id: UUID) throws -> MeetingRecordingEntry? {
        guard let audio = try audioURL(id: id) else { return nil }
        return try recoverEntry(id: id, audio: audio)
    }

    func playable(id: UUID) throws -> (entry: MeetingRecordingEntry, audioURL: URL)? {
        guard let audio = try audioURL(id: id) else { return nil }
        return (try recoverEntry(id: id, audio: audio), audio)
    }

    private func recoverEntry(id: UUID, audio: URL) throws -> MeetingRecordingEntry {
        if let saved = try? readEntry(id: id, from: audio.deletingLastPathComponent()) { return saved }
        // 손상된 메타데이터 때문에 다른 항목을 숨기거나 이 파일을 삭제하지 못하게 하지 않는다.
        let date = try audio.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
        let file = try? AVAudioFile(forReading: audio)
        let duration = file.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
        return MeetingRecordingEntry(id: id, savedAt: date, duration: duration)
    }

    func audioURL(id: UUID) throws -> URL? {
        let audio = package(id).appending(path: audioName, directoryHint: .notDirectory)
        do {
            guard try audio.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw StoreError.invalidRecording
            }
            return audio
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    func applyRetranscription(_ draft: MeetingRetranscription.Draft, selected: Set<UUID>,
                              archive: MeetingHistoryStore = .local) async throws -> SavedMeeting {
        try Task.checkCancellation()
        let id = draft.sessionID
        guard try audioURL(id: id) != nil else { throw MeetingRetranscription.RevisionError.missingAudio }
        guard adoptingTranscripts.insert(id).inserted else { throw StoreError.adoptionInProgress }
        defer { adoptingTranscripts.remove(id) }
        return try await archive.applyRetranscription(draft, selected: selected)
    }

    func delete(id: UUID) throws {
        guard !adoptingTranscripts.contains(id) else { throw StoreError.adoptionInProgress }
        guard let audio = try audioURL(id: id) else { return }
        // 실제 음성을 먼저 삭제한다. 메타데이터 정리에 실패해도 재생 가능한 파일은 남지 않는다.
        try FileManager.default.removeItem(at: audio)
        try? FileManager.default.removeItem(at: package(id))
    }

    private func stagingDirectory(_ phase: String, id: UUID) -> URL {
        directory.appending(path: "\(phase)-\(getpid())-\(Self.processStamp)-\(id.uuidString)", directoryHint: .isDirectory)
    }

    private func package(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func readEntry(id: UUID, from url: URL) throws -> MeetingRecordingEntry {
        let data = try Data(contentsOf: url.appending(path: manifestName))
        guard let entry = try? decoder.decode(MeetingRecordingEntry.self, from: data),
              entry.id == id, entry.duration.isFinite, entry.duration > 0 else { throw StoreError.invalidRecording }
        return entry
    }

    // 파일을 복사하거나 기존 녹음을 덮어쓰지 않고, 닫힌 패키지 전체를 한 번에 보여 준다.
    private func moveExclusively(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw StoreError.alreadySaved }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    private enum StoreError: LocalizedError {
        case alreadySaved, invalidRecording, adoptionInProgress

        var errorDescription: String? {
            switch self {
            case .alreadySaved: "이미 저장된 녹음입니다."
            case .invalidRecording: "녹음 파일이 비어 있거나 손상되었습니다."
            case .adoptionInProgress: "이 녹음의 전사 변경을 반영하는 중입니다. 작업이 끝난 뒤 다시 시도해 주세요."
            }
        }
    }
}
