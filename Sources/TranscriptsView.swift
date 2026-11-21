import AVFoundation
import SwiftUI

struct TranscriptsView: View {
    @ObservedObject var library: TranscriptLibrary
    @Binding var selection: SavedTranscript.ID?
    @Binding var filter: TranscriptFilter
    @State private var searchText = ""
    @State private var confirmsBulkTrash = false
    @State private var pendingTrash: Set<SavedTranscript.ID> = []

    private var visibleEntries: [SavedTranscript] {
        let base = library.transcripts(matching: filter)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter { library.matchesSearch($0, query: query) }
    }

    private var selected: SavedTranscript? {
        visibleEntries.first { $0.id == selection }
    }

    var body: some View {
        NavigationSplitView {
            List(visibleEntries, selection: $selection) { entry in
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(entry.source).fontWeight(.medium)
                            if library.isBusy(entry) {
                                Image(systemName: "waveform").foregroundStyle(.secondary)
                            }
                        }
                        Text(entry.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                        Text(entry.preview)
                            .font(.subheadline).foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    TranscriptStarButton(library: library, entry: entry)
                }
                .padding(.vertical, 5)
                .tag(entry.id)
                .contextMenu {
                    Button("Copy Text") { library.copy(entry) }
                    Button("Copy with Timestamps") { library.copyWithTimestamps(entry) }
                    Divider()
                    Button("Export as Plain Text (.txt)…") { library.exportPlainText(entry) }
                    Button("Export as Markdown (.md)…") { library.exportMarkdown(entry) }
                    Divider()
                    Button("Show in Finder") { library.reveal(entry) }
                    Divider()
                    Button("Move to Trash", role: .destructive) { library.moveToTrash(entry) }
                        .disabled(library.isBusy(entry))
                }
            }
            .searchable(text: $searchText, prompt: "Search transcripts")
            .navigationTitle("Transcripts")
            .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 360)
            .overlay {
                if visibleEntries.isEmpty {
                    if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        ContentUnavailableView(
                            filter.emptyTitle,
                            systemImage: filter == .starred ? "star" : "text.bubble"
                        )
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    TranscriptFilterMenu(filter: $filter)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button("Trash Unstarred…", systemImage: "trash", role: .destructive) {
                    pendingTrash = Set(library.trashableUnstarred.map(\.id))
                    confirmsBulkTrash = !pendingTrash.isEmpty
                }
                .disabled(library.trashableUnstarred.isEmpty)
                .frame(maxWidth: .infinity)
                .padding(12)
            }
        } detail: {
            if let selected {
                TranscriptDetail(entry: selected, library: library)
            } else {
                ContentUnavailableView("Select a transcript", systemImage: "text.alignleft")
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Refresh", systemImage: "arrow.clockwise", action: library.reload)
                if let selected {
                    Menu {
                        Button("Export as Plain Text (.txt)…") {
                            library.exportPlainText(selected)
                        }
                        Button("Export as Markdown (.md)…") {
                            library.exportMarkdown(selected)
                        }
                        Divider()
                        Button("Copy with Timestamps") {
                            library.copyWithTimestamps(selected)
                        }
                        Button("Copy Plain Text") {
                            library.copy(selected)
                        }
                    } label: {
                        Label("Export…", systemImage: "square.and.arrow.up")
                    }
                    .help("Export options")

                    Button("Copy Text", systemImage: "doc.on.doc") { library.copy(selected) }
                    Button("Show in Finder", systemImage: "folder") { library.reveal(selected) }
                    Button("Move to Trash", systemImage: "trash", role: .destructive) {
                        library.moveToTrash(selected)
                    }
                    .disabled(library.isBusy(selected))
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let message = library.problem ?? library.notice {
                HStack {
                    Text(message).font(.caption)
                        .foregroundStyle(library.problem == nil ? Color.secondary : .orange)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(.bar)
            }
        }
        .frame(minWidth: 740, minHeight: 450)
        .alert("Move unstarred transcripts to the Trash?", isPresented: $confirmsBulkTrash, presenting: pendingTrash) { ids in
            Button("Move to Trash", role: .destructive) { library.moveUnstarredToTrash(confirmedIDs: ids) }
            Button("Cancel", role: .cancel) { }
        } message: { ids in
            Text("\(ids.count) \(ids.count == 1 ? "transcript" : "transcripts") will move to the Trash. Audio recordings will stay in place.")
        }
        .onAppear(perform: library.reload)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.reload()
        }
        .onChange(of: visibleEntries.map(\.id), initial: true) { _, ids in
            if !ids.contains(where: { $0 == selection }) { selection = ids.first }
        }
    }
}

struct TranscriptFilterMenu: View {
    @Binding var filter: TranscriptFilter

    var body: some View {
        Menu {
            Picker("Show Transcripts", selection: $filter) {
                ForEach(TranscriptFilter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(filter == .all ? "Filter" : filter.rawValue, systemImage: "line.3.horizontal.decrease")
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help("Filter transcripts")
    }
}

struct TranscriptStarButton: View {
    @ObservedObject var library: TranscriptLibrary
    let entry: SavedTranscript
    var body: some View {
        let isStarred = library.isStarred(entry)
        let title = isStarred ? "Unstar Transcript" : "Star Transcript"
        Button {
            library.toggleStar(entry)
        } label: {
            Image(systemName: isStarred ? "star.fill" : "star")
                .foregroundStyle(isStarred ? Color.orange : Color.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(title)
    }
}

private struct TranscriptDetail: View {
    let entry: SavedTranscript
    @ObservedObject var library: TranscriptLibrary
    @State private var content = ""
    @StateObject private var playerModel = AudioPlayerModel()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.source).font(.title2.weight(.semibold))
                        Text(entry.date, format: .dateTime.year().month(.wide).day().hour().minute())
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Divider()
                    Text(content)
                        .font(.body).lineSpacing(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !playerModel.availableTracks.isEmpty {
                Divider()
                AudioPlayerTransportBar(model: playerModel, session: entry.session)
            }
        }
        .task(id: entry) {
            do {
                content = try library.content(of: entry)
            } catch {
                content = "Could not open this transcript. \(error.localizedDescription)"
            }
            playerModel.loadAudio(for: entry)
        }
        .onDisappear {
            playerModel.stop()
        }
    }
}

private struct AudioPlayerTransportBar: View {
    @ObservedObject var model: AudioPlayerModel
    let session: URL

    var body: some View {
        VStack(spacing: 8) {
            if let error = model.playbackError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }

            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Button {
                        model.skip(seconds: -5)
                    } label: {
                        Image(systemName: "gobackward.5")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(.plain)
                    .help("Skip back 5 seconds")
                    .disabled(model.player == nil)

                    Button {
                        model.togglePlayPause()
                    } label: {
                        Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help(model.isPlaying ? "Pause audio" : "Play audio")
                    .disabled(model.player == nil)

                    Button {
                        model.skip(seconds: 5)
                    } label: {
                        Image(systemName: "goforward.5")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(.plain)
                    .help("Skip forward 5 seconds")
                    .disabled(model.player == nil)
                }

                Text(formatDuration(model.currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 40, alignment: .trailing)

                Slider(
                    value: Binding(
                        get: { model.currentTime },
                        set: { model.seek(to: $0) }
                    ),
                    in: 0...max(model.duration, 0.01)
                )
                .disabled(model.player == nil || model.duration <= 0)

                Text("-" + formatDuration(max(0, model.duration - model.currentTime)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 45, alignment: .leading)

                if model.availableTracks.count > 1 {
                    Picker("Track", selection: Binding(
                        get: { model.selectedTrack ?? .system },
                        set: { model.selectTrack($0, in: session) }
                    )) {
                        ForEach(model.availableTracks, id: \.self) { track in
                            Text(track.title).tag(track)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                } else if let track = model.selectedTrack {
                    Text(track.title)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }

    private func formatDuration(_ time: TimeInterval) -> String {
        guard !time.isNaN && !time.isInfinite else { return "00:00" }
        let total = Int(max(0, time))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

@MainActor
final class AudioPlayerModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var playbackError: String?
    @Published var availableTracks: [RecordingTrack] = []
    @Published var selectedTrack: RecordingTrack?

    private(set) var player: AVAudioPlayer?
    private var timer: Timer?

    func loadAudio(for entry: SavedTranscript) {
        stop()
        let session = entry.session
        let systemURL = RecordingTrack.system.audioURL(in: session)
        let micURL = RecordingTrack.microphone.audioURL(in: session)

        var tracks: [RecordingTrack] = []
        if FileManager.default.fileExists(atPath: systemURL.path) {
            tracks.append(.system)
        }
        if FileManager.default.fileExists(atPath: micURL.path) {
            tracks.append(.microphone)
        }
        availableTracks = tracks

        guard !tracks.isEmpty else {
            selectedTrack = nil
            player = nil
            duration = 0
            currentTime = 0
            playbackError = nil
            return
        }

        let preferred: RecordingTrack = entry.url.lastPathComponent.contains("microphone") ? .microphone : .system
        let trackToSelect = tracks.contains(preferred) ? preferred : tracks[0]
        selectTrack(trackToSelect, in: session)
    }

    func selectTrack(_ track: RecordingTrack, in session: URL) {
        stop()
        selectedTrack = track
        let fileURL = track.audioURL(in: session)
        do {
            let p = try AVAudioPlayer(contentsOf: fileURL)
            p.delegate = self
            p.prepareToPlay()
            player = p
            duration = p.duration
            currentTime = 0
            playbackError = nil
        } catch {
            player = nil
            duration = 0
            currentTime = 0
            playbackError = "Unable to load \(track.rawValue).caf: \(error.localizedDescription)"
        }
    }

    func togglePlayPause() {
        guard let player else { return }
        if player.isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard let player else { return }
        if player.play() {
            isPlaying = true
            startTimer()
        } else {
            playbackError = "Failed to start audio playback."
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        stopTimer()
        if let player {
            currentTime = player.currentTime
        }
    }

    func stop() {
        player?.stop()
        isPlaying = false
        stopTimer()
        currentTime = 0
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = max(0, min(time, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    func skip(seconds: TimeInterval) {
        guard let player else { return }
        seek(to: player.currentTime + seconds)
    }

    private func startTimer() {
        stopTimer()
        let t = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if !player.isPlaying && self.isPlaying {
                    self.isPlaying = false
                    self.stopTimer()
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.stopTimer()
            self.currentTime = 0
            self.player?.currentTime = 0
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor in
            self.isPlaying = false
            self.stopTimer()
            if let error {
                self.playbackError = "Audio playback error: \(error.localizedDescription)"
            }
        }
    }

    isolated deinit {
        timer?.invalidate()
    }
}
