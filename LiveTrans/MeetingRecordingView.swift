import AVFoundation
import SwiftUI

struct MeetingRecordingListView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var path: [UUID] = []
    @State private var status = Status.loading
    @State private var reload = 0
    @State private var waiting: [MeetingRecordingEntry] = []
    @State private var updatingWaiting = false
    @State private var waitingError: String?
    @State private var deleteWaitingTarget: MeetingRecordingEntry?

    private enum Status {
        case loading
        case ready([MeetingRecordingEntry])
        case failed
    }

    var body: some View {
        NavigationStack(path: $path) {
            recordings
                .navigationTitle("회의 녹음")
                .navigationDestination(for: UUID.self) { id in
                    MeetingRecordingPlayerView(recordingID: id)
                }
                .toolbar {
                    if path.isEmpty {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("닫기") { dismiss() }
                        }
                    }
                }
        }
        .safeAreaInset(edge: .bottom) {
            if path.isEmpty, !waiting.isEmpty || waitingError != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if !waiting.isEmpty {
                        Button("완료한 녹음 다시 보관", systemImage: "arrow.clockwise", action: retrySave)
                            .disabled(updatingWaiting)
                    }
                    if let waitingError {
                        Text(waitingError).font(.callout).foregroundStyle(Palette.onAir)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(Palette.surfaceElevated)
                .overlay(alignment: .top) { Palette.rule.frame(height: 1) }
            }
        }
        .alert("보관 대기 녹음을 삭제할까요?", isPresented: Binding {
            deleteWaitingTarget != nil
        } set: { presented in
            if !presented { deleteWaitingTarget = nil }
        }, presenting: deleteWaitingTarget) { entry in
            Button("오디오 삭제", role: .destructive) { deleteWaiting(entry) }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("완료한 오디오만 영구 삭제됩니다. 전사 텍스트, 번역, 회의록은 남습니다.")
        }
        // 플레이어에서 돌아올 때 삭제 여부를 저장소에서 다시 확인한다.
        .task(id: path.isEmpty ? reload : nil) {
            guard path.isEmpty else { return }
            await loadRecordings()
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }

    @ViewBuilder
    private var recordings: some View {
        switch status {
        case .loading:
            ProgressView("회의 녹음을 불러오는 중…")
        case .ready(let entries):
            let playback = MeetingRecordingPlayback.shared
            let hasSaved = entries.contains(where: { !playback.isUnavailable($0.id) })
            if hasSaved || !waiting.isEmpty {
                List {
                    if hasSaved {
                        Section {
                            ForEach(entries) { entry in
                                if !playback.isUnavailable(entry.id) {
                                    NavigationLink(value: entry.id) { label(for: entry) }
                                }
                            }
                        } header: {
                            editorialSectionHeader("보관한 녹음")
                        }
                    }
                    if !waiting.isEmpty {
                        Section {
                            ForEach(waiting) { entry in
                                HStack {
                                    label(for: entry)
                                    Spacer()
                                    Button("대기 녹음 삭제", systemImage: "trash", role: .destructive) {
                                        deleteWaitingTarget = entry
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(updatingWaiting)
                                }
                            }
                        } header: {
                            editorialSectionHeader("보관 대기")
                        }
                    }
                }
                .listStyle(.plain)
                .editorialSheetChrome()
            } else {
                ContentUnavailableView("저장된 회의 녹음이 없습니다", systemImage: "waveform")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.background)
            }
        case .failed:
            ContentUnavailableView {
                Label("회의 녹음을 불러오지 못했습니다", systemImage: "exclamationmark.circle")
            } description: {
                Text("저장된 녹음 목록을 다시 불러올 수 있습니다.")
            } actions: {
                Button("다시 시도") {
                    status = .loading
                    reload += 1
                }
            }
        }
    }

    private func label(for entry: MeetingRecordingEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.savedAt, format: .dateTime.year().month().day().hour().minute())
                .font(Typography.meta)
                .foregroundStyle(Palette.foreground)
            Text("길이 \(recordingTime(entry.duration))")
                .font(Typography.meta)
                .foregroundStyle(Palette.mutedForeground)
        }
        .padding(.vertical, 4)
    }

    private func loadRecordings() async {
        let store = MeetingRecordingStore.local
        let pending = await store.waitingRecordings()
        guard !Task.isCancelled else { return }
        waiting = pending
        do {
            let entries = try await store.list()
            guard !Task.isCancelled else { return }
            status = .ready(entries)
        } catch {
            guard !Task.isCancelled else { return }
            status = .failed
        }
    }

    private func retrySave() {
        updateWaiting(errorMessage: "녹음을 아직 보관하지 못했습니다.") {
            try await MeetingRecordingStore.local.retryFinishedRecordings()
        }
    }

    private func deleteWaiting(_ entry: MeetingRecordingEntry) {
        updateWaiting(errorMessage: "보관 대기 녹음을 삭제하지 못했습니다.") {
            try await MeetingRecordingStore.local.deleteWaiting(id: entry.id)
        }
    }

    private func updateWaiting(errorMessage: String, operation: @escaping @MainActor () async throws -> Void) {
        updatingWaiting = true
        waitingError = nil
        Task {
            do { try await operation() }
            catch { waitingError = errorMessage }
            await loadRecordings()
            updatingWaiting = false
        }
    }
}

struct MeetingRecordingPlayerView: View {
    let recordingID: UUID
    let startAt: Double?

    @Environment(\.dismiss) private var dismiss
    @State private var status = Status.loading
    @State private var position: TimeInterval = 0
    @State private var isPlaying = false
    @State private var showsDeleteConfirmation = false
    @State private var playbackError: String?
    @State private var reload = 0

    private var playback: MeetingRecordingPlayback { .shared }

    init(recordingID: UUID, startAt: Double? = nil) {
        self.recordingID = recordingID
        self.startAt = startAt
    }

    private enum Status {
        case loading
        case missing
        case ready(MeetingRecordingEntry, AVAudioPlayer)
        case unplayable(String)
        case failed(String)
        case deleting

        var canDelete: Bool {
            switch self {
            case .ready, .unplayable: true
            default: false
            }
        }

        var isDeleting: Bool {
            if case .deleting = self { true } else { false }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            playerContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                if status.canDelete {
                    Button("오디오 삭제", role: .destructive) { showsDeleteConfirmation = true }
                }
                Spacer()
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(status.isDeleting)
            }
            .padding()
            .background(Palette.background)
            .overlay(alignment: .top) { Palette.rule.frame(height: 1) }
        }
        .editorialSheetChrome()
        .navigationTitle("회의 녹음 재생")
        .interactiveDismissDisabled(status.isDeleting)
        .alert("이 녹음 오디오를 삭제할까요?", isPresented: $showsDeleteConfirmation) {
            Button("오디오 삭제", role: .destructive, action: deleteRecording)
            Button("취소", role: .cancel) {}
        } message: {
            Text("녹음 오디오만 영구 삭제됩니다. 연결된 모든 저장 사본의 전사 텍스트, 번역, 회의록은 그대로 남습니다.")
        }
        .alert("재생할 수 없습니다", isPresented: Binding {
            playbackError != nil
        } set: { presented in
            if !presented { playbackError = nil }
        }, presenting: playbackError) { _ in
            Button("확인", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .task(id: reload) { await loadRecording(autoplay: reload == 0) }
        .onChange(of: playback.isUnavailable(recordingID)) { _, unavailable in
            if unavailable, !status.isDeleting {
                stopPlayback(newStatus: .missing)
            } else if !unavailable, case .missing = status {
                reload += 1
            }
        }
        .task(id: isPlaying) {
            while !Task.isCancelled, updatePosition() {
                do { try await Task.sleep(for: .milliseconds(150)) }
                catch { return }
            }
        }
        .onDisappear { stopPlayback(newStatus: .loading) }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 270)
        #endif
    }

    @ViewBuilder
    private var playerContent: some View {
        switch status {
        case .loading:
            ProgressView("녹음을 불러오는 중…")
        case .missing:
            ContentUnavailableView("저장된 녹음이 없습니다", systemImage: "waveform",
                                   description: Text("녹음이 삭제되었거나 이 기기에 저장되어 있지 않습니다."))
        case .ready(let entry, let player):
            controls(for: entry, duration: player.duration)
        case .unplayable(let reason):
            ContentUnavailableView("녹음을 재생할 수 없습니다", systemImage: "exclamationmark.circle",
                                   description: Text(reason))
        case .failed(let reason):
            ContentUnavailableView {
                Label("녹음 작업을 완료하지 못했습니다", systemImage: "exclamationmark.circle")
            } description: {
                Text(reason)
            } actions: {
                Button("다시 불러오기") {
                    status = .loading
                    reload += 1
                }
            }
        case .deleting:
            ProgressView("녹음 오디오를 삭제하는 중…")
        }
    }

    private func controls(for entry: MeetingRecordingEntry, duration: TimeInterval) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                Text(entry.savedAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.headline)
                VStack(spacing: 4) {
                    Slider(value: Binding(get: { position }, set: seek), in: 0...duration)
                        .accessibilityLabel("재생 위치")
                        .accessibilityValue("\(recordingTime(position)) / \(recordingTime(duration))")
                    HStack {
                        Text(recordingTime(position))
                        Spacer()
                        Text(recordingTime(duration))
                    }
                    .font(Typography.meta)
                    .foregroundStyle(Palette.mutedForeground)
                    .accessibilityHidden(true)
                }
                Button(action: togglePlayback) {
                    if isPlaying {
                        Label("일시 정지", systemImage: "pause.fill")
                    } else {
                        Label("재생", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.primary)
            }
            .frame(maxWidth: 400)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func loadRecording(autoplay: Bool) async {
        let store = MeetingRecordingStore.local
        do {
            guard !playback.isUnavailable(recordingID), let entry = try await store.entry(id: recordingID),
                  let url = try await store.audioURL(id: recordingID) else {
                guard !Task.isCancelled else { return }
                status = .missing
                return
            }
            guard !Task.isCancelled, !playback.isUnavailable(recordingID) else { return }
            let player: AVAudioPlayer
            do {
                player = try AVAudioPlayer(contentsOf: url)
            } catch {
                let audioExists = try await store.audioURL(id: recordingID) != nil
                guard !Task.isCancelled else { return }
                status = audioExists ? .unplayable("저장된 오디오 파일을 읽을 수 없습니다.") : .missing
                return
            }
            guard player.duration.isFinite, player.duration > 0 else {
                status = .unplayable("재생할 수 있는 오디오가 없습니다.")
                return
            }
            if let startAt {
                guard startAt >= 0, startAt < player.duration else {
                    status = .unplayable("이 문단의 위치가 녹음 범위를 벗어났습니다.")
                    return
                }
            }
            position = startAt ?? 0
            status = .ready(entry, player)
            if autoplay, startAt != nil { play(player) }
        } catch {
            guard !Task.isCancelled else { return }
            status = .failed("녹음을 불러오지 못했습니다.")
        }
    }

    private func seek(to time: TimeInterval) {
        guard case .ready(_, let player) = status else { return }
        player.currentTime = time
        position = time
    }

    private func togglePlayback() {
        guard case .ready(_, let player) = status else { return }
        if isPlaying { pause(player) } else { play(player) }
    }

    private func play(_ player: AVAudioPlayer) {
        if position >= player.duration { position = 0 }
        do {
            try playback.play(player, recordingID: recordingID, at: position)
            isPlaying = true
        } catch {
            playbackError = error.localizedDescription
        }
    }

    private func pause(_ player: AVAudioPlayer) {
        position = player.currentTime
        isPlaying = false
        playback.stop(player)
    }

    private func updatePosition() -> Bool {
        guard isPlaying, case .ready(_, let player) = status else { return false }
        if Transcriber.isRecordingAudioInput || !player.isPlaying {
            pause(player)
            return false
        }
        position = player.currentTime
        return true
    }

    private func stopPlayback(newStatus: Status) {
        if case .ready(_, let player) = status { playback.stop(player) }
        status = newStatus
        isPlaying = false
    }

    private func deleteRecording() {
        guard playback.beginDeletion(recordingID) else {
            stopPlayback(newStatus: .missing)
            return
        }
        stopPlayback(newStatus: .deleting)
        Task {
            let store = MeetingRecordingStore.local
            do {
                try await store.delete(id: recordingID)
                status = .missing
            } catch {
                do {
                    if try await store.entry(id: recordingID) == nil {
                        status = .missing
                        return
                    }
                } catch {}
                status = .failed("녹음 오디오를 삭제하지 못했습니다.")
                playback.cancelDeletion(recordingID)
            }
        }
    }
}

private func recordingTime(_ seconds: TimeInterval) -> String {
    guard let wholeSeconds = Int(exactly: seconds.rounded(.down)), wholeSeconds >= 0 else { return "—" }
    if wholeSeconds >= 3600 {
        return String(format: "%lld:%02lld:%02lld", wholeSeconds / 3600, wholeSeconds / 60 % 60, wholeSeconds % 60)
    }
    return String(format: "%lld:%02lld", wholeSeconds / 60, wholeSeconds % 60)
}
