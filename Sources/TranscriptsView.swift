import AVFoundation
import SwiftUI

struct TranscriptsView: View {
    @ObservedObject var library: TranscriptLibrary
    @Binding var selection: SavedTranscript.ID?
    @Binding var filter: TranscriptFilter

    @State private var searchText = ""
    @State private var searchMode: SearchMode = .hybrid
    @State private var searchResults: [SearchResultDocument] = []
    @State private var searchResultsByID: [SavedTranscript.ID: SearchResultDocument] = [:]
    @State private var isSearching = false
    @State private var targetJumpTime: TimeInterval?
    @State private var targetSegmentID: Int?
    @State private var confirmsBulkTrash = false
    @State private var pendingTrash: Set<SavedTranscript.ID> = []

    private var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var visibleEntries: [SavedTranscript] {
        let base = library.transcripts(matching: filter)
        guard isSearchActive else { return base }

        let entryMap = Dictionary(uniqueKeysWithValues: base.map { ($0.id, $0) })
        let bySession = Dictionary(grouping: base) { $0.session.standardizedFileURL }
        var ordered: [SavedTranscript] = []
        var seenIDs: Set<SavedTranscript.ID> = []

        for result in searchResults {
            if let entry = entryMap[result.id] {
                if seenIDs.insert(entry.id).inserted {
                    ordered.append(entry)
                }
            } else if result.trackType == "brief",
                      let sessionEntry = bySession[result.sessionURL.standardizedFileURL]?.first {
                if seenIDs.insert(sessionEntry.id).inserted {
                    ordered.append(sessionEntry)
                }
            } else if filter == .all, result.trackType != "brief" {
                let entry = SavedTranscript(
                    url: result.url,
                    date: result.date,
                    source: result.sourceTitle,
                    preview: result.topSnippet
                )
                if seenIDs.insert(entry.id).inserted {
                    ordered.append(entry)
                }
            }
        }
        return ordered
    }

    private var selected: SavedTranscript? {
        visibleEntries.first { $0.id == selection }
    }

    var body: some View {
        NavigationSplitView {
            List(visibleEntries, selection: $selection) { entry in
                let searchDoc = searchResultsByID[entry.id]
                TranscriptSidebarRow(
                    entry: entry,
                    library: library,
                    searchDoc: searchDoc,
                    isSearchActive: isSearchActive,
                    onJumpToSegment: { segment in
                        selection = entry.id
                        targetJumpTime = segment.timestamp
                        targetSegmentID = segment.segmentIndex
                    }
                )
                .padding(.vertical, 5)
                .tag(entry.id)
                .contextMenu {
                    Button("Copy Text") { library.copy(entry) }
                    Button("Copy with Timestamps") { library.copyWithTimestamps(entry) }
                    if library.hasMultipleTracks(in: entry.session) {
                        Button("Copy Merged Session Timeline") { library.copyMergedTimeline(for: entry.session) }
                    }
                    if let brief = library.brief(for: entry.session) {
                        Button("Copy Brief as Markdown") { library.copyBriefMarkdown(brief, entry: entry) }
                    }
                    Divider()
                    Button("Export as Plain Text (.txt)…") { library.exportPlainText(entry) }
                    Button("Export as Markdown (.md)…") { library.exportMarkdown(entry) }
                    if let brief = library.brief(for: entry.session) {
                        Button("Export Brief (.md)…") { library.exportBriefMarkdown(brief, entry: entry) }
                    }
                    Button("Export as SubRip (.srt)…") { library.exportSRT(entry) }
                    Button("Export as WebVTT (.vtt)…") { library.exportVTT(entry) }
                    if library.hasMultipleTracks(in: entry.session) {
                        Button("Export Merged Session (.md)…") { library.exportMergedMarkdown(for: entry) }
                    }
                    Button("Export Audio as M4A (.m4a)…") { library.exportAudioM4A(entry) }
                    Divider()
                    Button("Show in Finder") { library.reveal(entry) }
                    Divider()
                    Button("Move to Trash", role: .destructive) { library.moveToTrash(entry) }
                        .disabled(library.isBusy(entry))
                }
            }
            .searchable(text: $searchText, prompt: "Search transcripts with FTS5 & AI")
            .navigationTitle("Transcripts")
            .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 380)
            .overlay {
                if visibleEntries.isEmpty {
                    if isSearchActive {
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
                VStack(spacing: 8) {
                    HStack {
                        TranscriptFilterMenu(filter: $filter)
                        Spacer()
                        if isSearching {
                            ProgressView()
                                .controlSize(.mini)
                        } else if isSearchActive {
                            Text("\(searchResults.count) \(searchResults.count == 1 ? "result" : "results")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if isSearchActive {
                        Picker("Search Mode", selection: $searchMode) {
                            ForEach(SearchMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                    }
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
                TranscriptDetail(
                    entry: selected,
                    library: library,
                    searchQuery: searchText,
                    targetJumpTime: $targetJumpTime,
                    targetSegmentID: $targetSegmentID
                )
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
                        Button("Export as SubRip (.srt)…") {
                            library.exportSRT(selected)
                        }
                        Button("Export as WebVTT (.vtt)…") {
                            library.exportVTT(selected)
                        }
                        if library.hasMultipleTracks(in: selected.session) {
                            Button("Export Merged Session (.md)…") {
                                library.exportMergedMarkdown(for: selected)
                            }
                        }
                        if let brief = library.brief(for: selected.session) {
                            Button("Export Meeting Brief (.md)…") {
                                library.exportBriefMarkdown(brief, entry: selected)
                            }
                        }
                        Divider()
                        Button("Export Audio as M4A (.m4a)…") {
                            library.exportAudioM4A(selected)
                        }
                        Divider()
                        Button("Copy with Timestamps") {
                            library.copyWithTimestamps(selected)
                        }
                        Button("Copy Plain Text") {
                            library.copy(selected)
                        }
                        if library.hasMultipleTracks(in: selected.session) {
                            Button("Copy Merged Session Timeline") {
                                library.copyMergedTimeline(for: selected.session)
                            }
                        }
                        if let brief = library.brief(for: selected.session) {
                            Button("Copy Brief as Markdown") {
                                library.copyBriefMarkdown(brief, entry: selected)
                            }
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
        .task(id: searchText + "|" + searchMode.rawValue) {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                searchResults = []
                searchResultsByID = [:]
                isSearching = false
                return
            }
            isSearching = true
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }

            let results = await library.search(query: query, mode: searchMode)
            guard !Task.isCancelled else { return }

            searchResults = results
            let entriesBySession = Dictionary(grouping: library.entries) { $0.session.standardizedFileURL }
            var map: [SavedTranscript.ID: SearchResultDocument] = [:]
            for r in results {
                if r.trackType == "brief",
                   let sessionEntry = entriesBySession[r.sessionURL.standardizedFileURL]?.first {
                    if map[sessionEntry.id] == nil {
                        map[sessionEntry.id] = r
                    }
                } else {
                    map[r.id] = r
                }
            }
            searchResultsByID = map
            isSearching = false
        }
    }
}

struct TranscriptSidebarRow: View {
    let entry: SavedTranscript
    @ObservedObject var library: TranscriptLibrary
    let searchDoc: SearchResultDocument?
    let isSearchActive: Bool
    let onJumpToSegment: (SearchResultSegment) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(entry.source).fontWeight(.medium)
                    if entry.hasBrief {
                        Label("Brief", systemImage: "sparkles")
                            .labelStyle(.iconOnly)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                            .help("Has on-device Meeting Brief")
                    }
                    if library.isBusy(entry) {
                        Image(systemName: "waveform").foregroundStyle(.secondary)
                    }
                    if let doc = searchDoc, isSearchActive {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkle.magnifyingglass")
                                .font(.system(size: 9))
                            Text("\(doc.totalMatchCount) \(doc.totalMatchCount == 1 ? "match" : "matches")")
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                        .foregroundStyle(Color.accentColor)
                    }
                }

                Text(entry.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)

                if let doc = searchDoc, isSearchActive {
                    Text(doc.attributedSnippet)
                        .font(.subheadline)
                        .lineLimit(3)

                    let timed = doc.matchedSegments.filter { $0.timestampLabel != nil }
                    if !timed.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                ForEach(timed.prefix(4)) { seg in
                                    Button {
                                        onJumpToSegment(seg)
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "play.fill").font(.system(size: 7))
                                            Text(seg.timestampLabel ?? "")
                                                .font(.caption2.monospacedDigit().weight(.medium))
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                    }
                                    .buttonStyle(.plain)
                                    .help("Jump to \(seg.timestampLabel ?? "") in transcript")
                                }
                                if timed.count > 4 {
                                    Text("+\(timed.count - 4)")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                } else {
                    Text(entry.preview)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            TranscriptStarButton(library: library, entry: entry)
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

struct TranscriptSegment: Identifiable, Equatable, Sendable {
    let id: Int
    let time: TimeInterval?
    let timestampLabel: String?
    let text: String
}

enum TranscriptParser: Sendable {
    private static let regex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^\[(?:(?:(\d+):)?(\d{1,2}):(\d{2}(?:[.,]\d+)?))\][ \t]*(.*)$"#
        )
    }()

    static func parse(text: String) -> [TranscriptSegment] {
        let lines = text.components(separatedBy: .newlines)
        var segments: [TranscriptSegment] = []
        var nextID = 0

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let nsString = trimmed as NSString
            let range = NSRange(location: 0, length: nsString.length)
            if let match = regex.firstMatch(in: trimmed, options: [], range: range) {
                let hoursStr = match.range(at: 1).location != NSNotFound ? nsString.substring(with: match.range(at: 1)) : nil
                let minutesStr = nsString.substring(with: match.range(at: 2))
                let secondsStr = nsString.substring(with: match.range(at: 3)).replacingOccurrences(of: ",", with: ".")
                let speechText = nsString.substring(with: match.range(at: 4))

                let hours = Double(hoursStr ?? "0") ?? 0
                let minutes = Double(minutesStr) ?? 0
                let seconds = Double(secondsStr) ?? 0
                let totalSeconds = hours * 3600 + minutes * 60 + seconds

                let label: String
                if let closingBracket = trimmed.firstIndex(of: "]") {
                    let start = trimmed.index(after: trimmed.startIndex)
                    label = String(trimmed[start..<closingBracket])
                } else {
                    label = String(format: "%02d:%02d", Int(minutes), Int(seconds))
                }

                segments.append(TranscriptSegment(
                    id: nextID,
                    time: totalSeconds,
                    timestampLabel: label,
                    text: speechText
                ))
            } else {
                segments.append(TranscriptSegment(
                    id: nextID,
                    time: nil,
                    timestampLabel: nil,
                    text: trimmed
                ))
            }
            nextID += 1
        }
        return segments
    }
}

enum DetailViewMode: String, CaseIterable {
    case brief = "Brief"
    case interactive = "Transcript"
    case scratchpad = "Scratchpad"
    case edit = "Edit"
}

private struct TranscriptDetail: View {
    let entry: SavedTranscript
    @ObservedObject var library: TranscriptLibrary
    var searchQuery: String = ""
    @Binding var targetJumpTime: TimeInterval?
    @Binding var targetSegmentID: Int?

    @AppStorage("defaultBriefTemplate") private var defaultBriefTemplate: BriefTemplate = .executiveBrief
    @State private var viewMode: DetailViewMode = .interactive
    @State private var content = ""
    @State private var editedContent = ""
    @State private var segments: [TranscriptSegment] = []
    @State private var bookmarks: [SessionBookmark] = []
    @State private var notes: String?
    @State private var showNotes = true
    @State private var isSaving = false
    @State private var saveErrorMessage: String?
    @State private var showUnsavedAlert = false
    @StateObject private var playerModel = AudioPlayerModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.source).font(.title2.weight(.semibold))
                    Text(entry.date, format: .dateTime.year().month(.wide).day().hour().minute())
                        .font(.subheadline).foregroundStyle(.secondary)
                }

                Spacer()

                Picker("View Mode", selection: Binding(
                    get: { viewMode },
                    set: { newMode in
                        if viewMode == .edit && newMode != .edit && editedContent != content {
                            showUnsavedAlert = true
                        } else {
                            if newMode == .edit {
                                editedContent = content
                            }
                            viewMode = newMode
                        }
                    }
                )) {
                    ForEach(DetailViewMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 12)

            Divider()

            if !bookmarks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Label("Bookmarks:", systemImage: "bookmark.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.orange)

                        ForEach(bookmarks) { b in
                            Button {
                                playerModel.seekAndPlay(to: b.timestamp)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "bookmark.fill")
                                        .font(.system(size: 9))
                                    Text(b.formattedTimestamp)
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                    if let label = b.label, !label.isEmpty {
                                        Text("· \(label)")
                                            .font(.caption)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(Color.orange.opacity(0.12), in: Capsule())
                                .foregroundStyle(Color.orange)
                            }
                            .buttonStyle(.plain)
                            .help("Jump audio playback to \(b.formattedTimestamp)")
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 6)
                }
                .background(Color.orange.opacity(0.04))
                Divider()
            }

            if let sessionNotes = notes, !sessionNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DisclosureGroup(isExpanded: $showNotes) {
                    Text(sessionNotes)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                } label: {
                    Label("Meeting Notes", systemImage: "note.text")
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
                Divider()
            }

            switch viewMode {
            case .brief:
                MeetingBriefView(
                    entry: entry,
                    library: library,
                    playerModel: playerModel,
                    defaultTemplate: defaultBriefTemplate
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .interactive:
                InteractiveSegmentsView(
                    segments: segments,
                    fallbackContent: content,
                    playerModel: playerModel,
                    searchQuery: searchQuery,
                    targetSegmentID: targetSegmentID
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .scratchpad:
                SessionScratchpadTabView(
                    session: entry.session,
                    library: library,
                    playerModel: playerModel
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .edit:
                TranscriptEditView(
                    content: content,
                    editedContent: $editedContent,
                    isSaving: isSaving,
                    errorMessage: saveErrorMessage,
                    onRevert: {
                        editedContent = content
                        saveErrorMessage = nil
                    },
                    onSave: saveChanges
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !playerModel.availableTracks.isEmpty {
                Divider()
                AudioPlayerTransportBar(model: playerModel, session: entry.session)
            }
        }
        .task(id: entry) {
            loadContent()
            playerModel.loadAudio(for: entry)
            if let jump = targetJumpTime {
                viewMode = .interactive
                playerModel.seek(to: jump)
            } else if targetSegmentID != nil {
                viewMode = .interactive
            } else if library.brief(for: entry.session) != nil {
                viewMode = .brief
            }
        }
        .onChange(of: targetJumpTime) { _, newTime in
            if let newTime {
                viewMode = .interactive
                playerModel.seek(to: newTime)
                playerModel.play()
            }
        }
        .onChange(of: entry.id) { _, _ in
            if targetJumpTime == nil && targetSegmentID == nil && library.brief(for: entry.session) != nil {
                viewMode = .brief
            } else {
                viewMode = .interactive
            }
            saveErrorMessage = nil
        }
        .onDisappear {
            playerModel.stop()
        }
        .alert("Unsaved Changes", isPresented: $showUnsavedAlert) {
            Button("Save and Switch") {
                saveChanges()
                viewMode = .interactive
            }
            Button("Discard Changes", role: .destructive) {
                editedContent = content
                saveErrorMessage = nil
                viewMode = .interactive
            }
            Button("Cancel", role: .cancel) {
                viewMode = .edit
            }
        } message: {
            Text("You have unsaved edits in the transcript. What would you like to do?")
        }
    }

    private func loadContent() {
        bookmarks = library.bookmarks(for: entry.session)
        notes = library.notes(for: entry.session)
        do {
            let loaded = try library.content(of: entry)
            content = loaded
            editedContent = loaded
            segments = TranscriptParser.parse(text: loaded)
            saveErrorMessage = nil
        } catch {
            content = "Could not open this transcript. \(error.localizedDescription)"
            editedContent = content
            segments = []
            saveErrorMessage = error.localizedDescription
        }
    }

    private func saveChanges() {
        isSaving = true
        saveErrorMessage = nil
        do {
            try library.save(entry, content: editedContent)
            content = editedContent
            segments = TranscriptParser.parse(text: editedContent)
            isSaving = false
        } catch {
            saveErrorMessage = error.localizedDescription
            isSaving = false
        }
    }
}

private struct InteractiveSegmentsView: View {
    let segments: [TranscriptSegment]
    let fallbackContent: String
    @ObservedObject var playerModel: AudioPlayerModel
    var searchQuery: String = ""
    var targetSegmentID: Int? = nil

    var body: some View {
        if segments.isEmpty {
            ScrollView {
                Text(fallbackContent)
                    .font(.body).lineSpacing(6)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(segments) { segment in
                            TranscriptSegmentRow(
                                segment: segment,
                                isActive: isSegmentActive(segment),
                                isTarget: segment.id == targetSegmentID,
                                searchQuery: searchQuery,
                                playerModel: playerModel
                            )
                            .id(segment.id)
                        }
                    }
                    .padding(24)
                }
                .onChange(of: targetSegmentID) { _, newID in
                    if let newID {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
                .onAppear {
                    if let targetSegmentID {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            withAnimation(.easeInOut(duration: 0.3)) {
                                proxy.scrollTo(targetSegmentID, anchor: .center)
                            }
                        }
                    }
                }
                .onChange(of: activeSegmentID) { _, newID in
                    if let newID, playerModel.isPlaying {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var activeSegmentID: Int? {
        guard !playerModel.availableTracks.isEmpty else { return nil }
        guard playerModel.isPlaying || playerModel.currentTime > 0 else { return nil }
        let timed = segments.filter { $0.time != nil }
        guard let first = timed.first, let firstTime = first.time, playerModel.currentTime >= firstTime else {
            return nil
        }
        return timed.last(where: { ($0.time ?? 0) <= playerModel.currentTime })?.id
    }

    private func isSegmentActive(_ segment: TranscriptSegment) -> Bool {
        activeSegmentID == segment.id
    }
}

private struct TranscriptSegmentRow: View {
    let segment: TranscriptSegment
    let isActive: Bool
    var isTarget: Bool = false
    var searchQuery: String = ""
    @ObservedObject var playerModel: AudioPlayerModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let label = segment.timestampLabel, let time = segment.time {
                Button {
                    playerModel.seek(to: time)
                    playerModel.play()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isActive ? "speaker.wave.2.fill" : "play.fill")
                            .font(.system(size: 8, weight: .bold))
                        Text(label)
                            .font(.caption.monospacedDigit().weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(isActive || isTarget ? Color.accentColor : Color.secondary.opacity(0.12))
                    )
                    .foregroundStyle(isActive || isTarget ? Color.white : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(playerModel.availableTracks.isEmpty)
                .help(playerModel.availableTracks.isEmpty ? "No audio recording available" : "Play from \(label)")
            }

            if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(TranscriptSearchIndex.highlightMatches(in: segment.text, query: searchQuery))
                    .font(.body)
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(segment.text)
                    .font(.body)
                    .lineSpacing(5)
                    .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.9))
                    .fontWeight(isActive ? .medium : .regular)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isTarget ? Color.accentColor.opacity(0.18) : (isActive ? Color.accentColor.opacity(0.12) : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isTarget ? Color.accentColor : (isActive ? Color.accentColor.opacity(0.28) : Color.clear), lineWidth: isTarget ? 1.5 : 1)
        )
        .animation(.easeInOut(duration: 0.2), value: isActive || isTarget)
    }
}

private struct TranscriptEditView: View {
    let content: String
    @Binding var editedContent: String
    let isSaving: Bool
    let errorMessage: String?
    let onRevert: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if editedContent != content {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                        Text("Unsaved changes")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                        Text("All changes saved")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }

                Spacer()

                if editedContent != content {
                    Button("Revert", action: onRevert)
                        .controlSize(.small)
                }

                Button {
                    onSave()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.down")
                        Text("Save Changes")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(editedContent == content || isSaving)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

            Divider()

            TextEditor(text: $editedContent)
                .font(.system(.body, design: .monospaced))
                .lineSpacing(4)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    func seekAndPlay(to time: TimeInterval) {
        seek(to: time)
        play()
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
