import AppKit
import AVFoundation
import os
import UniformTypeIdentifiers

private let log = Logger(subsystem: "AudioCapture", category: "TranscriptLibrary")

struct SavedTranscript: Identifiable, Hashable {
    let url: URL
    let date: Date
    let source: String
    let preview: String

    var id: String { url.path }
    var session: URL { url.deletingLastPathComponent() }

    var bookmarksURL: URL { session.appendingPathComponent("bookmarks.json") }
    var notesURL: URL { session.appendingPathComponent("notes.txt") }
    var scratchpadURL: URL { session.appendingPathComponent("scratchpad.json") }
    var briefURL: URL { session.appendingPathComponent("brief.json") }

    var hasBookmarks: Bool { FileManager.default.fileExists(atPath: bookmarksURL.path) }
    var hasNotes: Bool { FileManager.default.fileExists(atPath: notesURL.path) }
    var hasBrief: Bool { FileManager.default.fileExists(atPath: briefURL.path) }

    func bookmarks() -> [SessionBookmark] {
        guard hasBookmarks, let data = try? Data(contentsOf: bookmarksURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([SessionBookmark].self, from: data)) ?? []
    }

    func notes() -> String? {
        guard hasNotes else { return nil }
        return try? String(contentsOf: notesURL, encoding: .utf8)
    }
}

enum TranscriptFilter: String, CaseIterable {
    case all = "All"
    case starred = "Starred"
    case unstarred = "Unstarred"

    var emptyTitle: String {
        switch self {
        case .all: "No transcripts yet"
        case .starred: "No starred transcripts"
        case .unstarred: "No unstarred transcripts"
        }
    }
}

@MainActor
final class TranscriptLibrary: ObservableObject {
    @Published private(set) var entries: [SavedTranscript] = []
    @Published private(set) var problem: String?
    @Published private(set) var notice: String?
    @Published var busySession: URL?
    @Published private(set) var isIndexing = false
    @Published private(set) var briefRevision = 0
    @Published private var starredIDs: Set<SavedTranscript.ID>

    public let searchIndex: TranscriptSearchIndex
    private let recordings: URL
    private let defaults: UserDefaults
    private let importedSessionsKey = "AudioCapture.importedTranscriptSessions"
    private static let starredIDsKey = "AudioCapture.starredTranscriptIDs"
    private var contentCache: [URL: String] = [:]

    init(recordings: URL, defaults: UserDefaults = .standard, searchIndex: TranscriptSearchIndex? = nil) {
        self.recordings = recordings
        self.defaults = defaults
        self.searchIndex = searchIndex ?? TranscriptSearchIndex(databaseURL: Self.defaultSearchDatabaseURL(recordings: recordings))
        starredIDs = Set(defaults.stringArray(forKey: Self.starredIDsKey) ?? [])
        startIndexing()
    }

    public static func defaultSearchDatabaseURL(recordings: URL) -> URL {
        recordings.deletingLastPathComponent().appendingPathComponent("SearchIndex.sqlite3")
    }

    func startIndexing() {
        isIndexing = true
        let recordingsFolder = recordings
        let imported = (defaults.stringArray(forKey: importedSessionsKey) ?? []).map { URL(fileURLWithPath: $0) }
        Task { [weak self, searchIndex] in
            await searchIndex.indexLibrary(recordingsFolder: recordingsFolder, importedSessions: imported)
            await MainActor.run { [weak self] in
                self?.isIndexing = false
            }
        }
    }

    func transcripts(matching filter: TranscriptFilter) -> [SavedTranscript] {
        switch filter {
        case .all: entries
        case .starred: entries.filter { isStarred($0) }
        case .unstarred: entries.filter { !isStarred($0) }
        }
    }

    func isStarred(_ entry: SavedTranscript) -> Bool {
        starredIDs.contains(entry.id)
    }

    func bookmarks(for session: URL) -> [SessionBookmark] {
        let url = session.appendingPathComponent("bookmarks.json")
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([SessionBookmark].self, from: data)) ?? []
    }

    func notes(for session: URL) -> String? {
        let url = session.appendingPathComponent("notes.txt")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func scratchpadDocument(for session: URL) -> ScratchpadDocument? {
        let url = session.appendingPathComponent("scratchpad.json")
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ScratchpadDocument.self, from: data)
    }

    func brief(for session: URL) -> MeetingBrief? {
        let url = session.appendingPathComponent("brief.json")
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MeetingBrief.self, from: data)
    }

    func saveBrief(_ brief: MeetingBrief, for session: URL) throws {
        let normalizedSession = Self.normalizedDirectory(session)
        let url = normalizedSession.appendingPathComponent("brief.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(brief)
        try data.write(to: url, options: .atomic)
        briefRevision &+= 1
        notice = "Meeting brief saved."
        problem = nil
        log.info("Saved meeting brief to \(url.path)")

        Task { [searchIndex] in
            await searchIndex.indexBrief(brief, sessionURL: normalizedSession)
        }
    }

    func briefInputs(
        for session: URL,
        fallbackEntry: SavedTranscript? = nil
    ) -> (transcript: String, scratchpadContext: String?, hash: String) {
        let normalizedSession = Self.normalizedDirectory(session)
        let sysURL = RecordingTrack.system.transcriptURL(in: normalizedSession)
        let micURL = RecordingTrack.microphone.transcriptURL(in: normalizedSession)
        let sysRaw = try? String(contentsOf: sysURL, encoding: .utf8)
        let micRaw = try? String(contentsOf: micURL, encoding: .utf8)

        let transcriptText: String
        if sysRaw != nil && micRaw != nil {
            let merged = Self.mergedTimeline(systemRaw: sysRaw, microphoneRaw: micRaw)
            transcriptText = merged.isEmpty ? (sysRaw ?? micRaw ?? "") : merged
        } else if let sysRaw, !sysRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            transcriptText = sysRaw
        } else if let micRaw, !micRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            transcriptText = micRaw
        } else if let fallbackEntry, let raw = try? content(of: fallbackEntry) {
            transcriptText = raw
        } else {
            transcriptText = ""
        }

        var contextBlocks: [String] = []
        if let doc = scratchpadDocument(for: normalizedSession) {
            if !doc.entries.isEmpty {
                let entryLines = doc.entries.map { "[\($0.formattedTimestamp)] \($0.text)" }
                contextBlocks.append("Timestamped Scratchpad Entries:\n" + entryLines.joined(separator: "\n"))
            }
            if let raw = doc.rawNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                contextBlocks.append("Scratchpad Freeform Notes:\n" + raw)
            }
        }
        if let plainNotes = notes(for: normalizedSession)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !plainNotes.isEmpty {
            contextBlocks.append("Session Notes:\n" + plainNotes)
        }
        let bookmarks = bookmarks(for: normalizedSession)
        if !bookmarks.isEmpty {
            let bLines = bookmarks.map { bookmark in
                if let label = bookmark.label, !label.isEmpty {
                    return "[\(bookmark.formattedTimestamp)] Bookmark: \(label)"
                }
                return "[\(bookmark.formattedTimestamp)] Marked important moment"
            }
            contextBlocks.append("Bookmarked Moments:\n" + bLines.joined(separator: "\n"))
        }

        let scratchpadContext = contextBlocks.isEmpty ? nil : contextBlocks.joined(separator: "\n\n")
        let hash = MeetingBriefFormatter.transcriptHash(
            transcript: transcriptText,
            scratchpadText: scratchpadContext
        )
        return (transcriptText, scratchpadContext, hash)
    }

    func copyBriefMarkdown(
        _ brief: MeetingBrief,
        entry: SavedTranscript,
        to pasteboard: NSPasteboard = .general
    ) {
        let md = MeetingBriefFormatter.markdown(
            for: brief,
            title: entry.source,
            date: entry.date,
            sessionName: entry.session.lastPathComponent
        )
        pasteboard.clearContents()
        guard pasteboard.setString(md, forType: .string) else {
            problem = "The clipboard could not be updated."
            return
        }
        problem = nil
        notice = "Meeting brief copied as Markdown."
    }

    func exportBriefMarkdown(_ brief: MeetingBrief, entry: SavedTranscript) {
        let md = MeetingBriefFormatter.markdown(
            for: brief,
            title: entry.source,
            date: entry.date,
            sessionName: entry.session.lastPathComponent
        )
        let defaultName = "\(entry.session.lastPathComponent)-brief.md"
        let mdType = UTType(filenameExtension: "md") ?? .plainText
        saveFile(suggestedName: defaultName, contentType: mdType, contents: md)
    }

    func toggleStar(_ entry: SavedTranscript) {
        guard entries.contains(where: { $0.id == entry.id }) else { return }
        if isStarred(entry) {
            starredIDs.remove(entry.id)
        } else {
            starredIDs.insert(entry.id)
        }
        defaults.set(starredIDs.sorted(), forKey: Self.starredIDsKey)
    }

    func rememberSession(_ session: URL) {
        let session = Self.normalizedDirectory(session)
        let hasTranscript = RecordingTrack.allCases.contains {
            FileManager.default.fileExists(atPath: $0.transcriptURL(in: session).path)
        } || FileManager.default.fileExists(atPath: session.appendingPathComponent("notes.txt").path)
        if hasTranscript, session.deletingLastPathComponent() != Self.normalizedDirectory(recordings) {
            var paths = defaults.stringArray(forKey: importedSessionsKey) ?? []
            if !paths.contains(session.path) {
                paths.append(session.path)
                defaults.set(paths, forKey: importedSessionsKey)
            }
        }
        Task { [searchIndex] in
            await searchIndex.indexSession(url: session)
        }
        reload()
    }

    func reload() {
        contentCache.removeAll()
        do {
            var sessions: [URL] = []
            if FileManager.default.fileExists(atPath: recordings.path) {
                sessions = try FileManager.default.contentsOfDirectory(
                    at: recordings, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
                ).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            }
            sessions += (defaults.stringArray(forKey: importedSessionsKey) ?? []).map { URL(fileURLWithPath: $0) }
            let uniqueSessions = Set(sessions.map(Self.normalizedDirectory))
            var found: [SavedTranscript] = []
            for session in uniqueSessions {
                for track in RecordingTrack.allCases {
                    let url = track.transcriptURL(in: session)
                    guard let values = try? url.resourceValues(
                        forKeys: [.isRegularFileKey, .contentModificationDateKey]
                    ), values.isRegularFile == true else { continue }
                    found.append(SavedTranscript(
                        url: url, date: values.contentModificationDate ?? .distantPast,
                        source: track.title, preview: preview(of: url)
                    ))
                }
                let notesURL = session.appendingPathComponent("notes.txt")
                if let values = try? notesURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]
                ), values.isRegularFile == true {
                    found.append(SavedTranscript(
                        url: notesURL, date: values.contentModificationDate ?? .distantPast,
                        source: "Notes", preview: preview(of: notesURL)
                    ))
                }
            }
            entries = found.sorted {
                $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
            }
            log.info("Transcript library reloaded: \(self.entries.count) transcript(s)")
            problem = nil
            startIndexing()
        } catch {
            log.error("Failed to load transcripts: \(error.localizedDescription)")
            problem = "Could not load transcripts. \(error.localizedDescription)"
        }
    }

    func content(of entry: SavedTranscript) throws -> String {
        if let cached = contentCache[entry.url] {
            return cached
        }
        guard entries.contains(where: { $0.id == entry.id }) else {
            throw CaptureError("This transcript is no longer in the library.")
        }
        let text = try String(contentsOf: entry.url, encoding: .utf8)
        contentCache[entry.url] = text
        return text
    }

    func save(_ entry: SavedTranscript, content: String) throws {
        guard entries.contains(where: { $0.id == entry.id }) else {
            throw CaptureError("This transcript is no longer in the library.")
        }
        try content.write(to: entry.url, atomically: true, encoding: .utf8)
        contentCache[entry.url] = content

        let modDate = (try? entry.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
        if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[idx] = SavedTranscript(
                url: entry.url,
                date: modDate,
                source: entry.source,
                preview: preview(of: entry.url)
            )
        }
        entries.sort {
            $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
        }
        problem = nil
        notice = "Transcript saved."
        log.info("Saved transcript to \(entry.url.path)")

        Task { [searchIndex] in
            let track = entry.url.deletingPathExtension().lastPathComponent
            await searchIndex.indexDocument(
                fileURL: entry.url,
                sessionURL: entry.session,
                sourceTitle: entry.source,
                trackType: track,
                content: content
            )
        }
    }

    func search(query: String, mode: SearchMode = .hybrid, limit: Int = 100) async -> [SearchResultDocument] {
        await searchIndex.search(query: query, mode: mode, limit: limit)
    }

    func matchesSearch(_ entry: SavedTranscript, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if entry.source.localizedCaseInsensitiveContains(trimmed) { return true }
        if entry.preview.localizedCaseInsensitiveContains(trimmed) { return true }
        if let fullText = try? content(of: entry), fullText.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        return false
    }

    func copy(_ entry: SavedTranscript, to pasteboard: NSPasteboard = .general) {
        do {
            let text = Self.plainText(try content(of: entry))
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                throw CaptureError("The clipboard could not be updated.")
            }
            problem = nil
            notice = "Transcript copied."
        } catch {
            problem = error.localizedDescription
        }
    }

    func copyWithTimestamps(_ entry: SavedTranscript, to pasteboard: NSPasteboard = .general) {
        do {
            let text = try content(of: entry)
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                throw CaptureError("The clipboard could not be updated.")
            }
            problem = nil
            notice = "Transcript copied with timestamps."
        } catch {
            problem = error.localizedDescription
        }
    }

    func markdownContent(of entry: SavedTranscript) throws -> String {
        let raw = try content(of: entry)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let dateStr = formatter.string(from: entry.date)
        return """
        # Transcript: \(entry.source)

        - **Date:** \(dateStr)
        - **Source:** \(entry.source)
        - **Session:** \(entry.session.lastPathComponent)

        ---

        \(raw)
        """
    }

    func exportPlainText(_ entry: SavedTranscript) {
        do {
            let text = Self.plainText(try content(of: entry))
            let defaultName = "\(entry.session.lastPathComponent)-\(entry.url.deletingPathExtension().lastPathComponent).txt"
            saveFile(suggestedName: defaultName, contentType: .plainText, contents: text)
        } catch {
            problem = "Could not prepare plain text export: \(error.localizedDescription)"
        }
    }

    func exportMarkdown(_ entry: SavedTranscript) {
        do {
            let md = try markdownContent(of: entry)
            let defaultName = "\(entry.session.lastPathComponent)-\(entry.url.deletingPathExtension().lastPathComponent).md"
            let mdType = UTType(filenameExtension: "md") ?? .plainText
            saveFile(suggestedName: defaultName, contentType: mdType, contents: md)
        } catch {
            problem = "Could not prepare Markdown export: \(error.localizedDescription)"
        }
    }

    func exportSRT(_ entry: SavedTranscript) {
        do {
            let srt = Self.srtContent(from: try content(of: entry))
            let defaultName = "\(entry.session.lastPathComponent)-\(entry.url.deletingPathExtension().lastPathComponent).srt"
            let srtType = UTType(filenameExtension: "srt") ?? .plainText
            saveFile(suggestedName: defaultName, contentType: srtType, contents: srt)
        } catch {
            problem = "Could not prepare SRT export: \(error.localizedDescription)"
        }
    }

    func exportVTT(_ entry: SavedTranscript) {
        do {
            let vtt = Self.vttContent(from: try content(of: entry))
            let defaultName = "\(entry.session.lastPathComponent)-\(entry.url.deletingPathExtension().lastPathComponent).vtt"
            let vttType = UTType(filenameExtension: "vtt") ?? .plainText
            saveFile(suggestedName: defaultName, contentType: vttType, contents: vtt)
        } catch {
            problem = "Could not prepare WebVTT export: \(error.localizedDescription)"
        }
    }

    func hasMultipleTracks(in session: URL) -> Bool {
        let sys = RecordingTrack.system.transcriptURL(in: session)
        let mic = RecordingTrack.microphone.transcriptURL(in: session)
        return FileManager.default.fileExists(atPath: sys.path)
            && FileManager.default.fileExists(atPath: mic.path)
    }

    func copyMergedTimeline(for session: URL, to pasteboard: NSPasteboard = .general) {
        let timeline = mergedTimelineText(for: session)
        guard !timeline.isEmpty else {
            problem = "No transcript text found to merge."
            return
        }
        pasteboard.clearContents()
        guard pasteboard.setString(timeline, forType: .string) else {
            problem = "The clipboard could not be updated."
            return
        }
        problem = nil
        notice = "Merged session timeline copied."
    }

    func exportMergedMarkdown(for entry: SavedTranscript) {
        let timeline = mergedTimelineText(for: entry.session)
        guard !timeline.isEmpty else {
            problem = "No transcript text found to merge."
            return
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let md = """
        # Session Transcript (Merged)

        - **Date:** \(formatter.string(from: entry.date))
        - **Session:** \(entry.session.lastPathComponent)

        ---

        \(timeline)
        """
        let defaultName = "\(entry.session.lastPathComponent)-merged.md"
        let mdType = UTType(filenameExtension: "md") ?? .plainText
        saveFile(suggestedName: defaultName, contentType: mdType, contents: md)
    }

    private func mergedTimelineText(for session: URL) -> String {
        let sysURL = RecordingTrack.system.transcriptURL(in: session)
        let micURL = RecordingTrack.microphone.transcriptURL(in: session)
        let sysRaw = try? String(contentsOf: sysURL, encoding: .utf8)
        let micRaw = try? String(contentsOf: micURL, encoding: .utf8)
        return Self.mergedTimeline(systemRaw: sysRaw, microphoneRaw: micRaw)
    }

    func exportAudioM4A(_ entry: SavedTranscript) {
        let trackName = entry.url.deletingPathExtension().lastPathComponent
        let preferredCAF = entry.session.appendingPathComponent("\(trackName).caf")
        let fallbackCAF = RecordingTrack.allCases
            .map { $0.audioURL(in: entry.session) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        let sourceAudio = FileManager.default.fileExists(atPath: preferredCAF.path) ? preferredCAF : fallbackCAF
        guard let sourceAudio else {
            problem = "No audio recording found in this session."
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export Audio as M4A"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(entry.session.lastPathComponent)-\(sourceAudio.deletingPathExtension().lastPathComponent).m4a"
        panel.allowedContentTypes = [.mpeg4Audio]
        NSApp.activate()
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self, response == .OK, let targetURL = panel.url else { return }
                await self.convertCAFToM4A(source: sourceAudio, destination: targetURL)
            }
        }
    }

    private func convertCAFToM4A(source: URL, destination: URL) async {
        try? FileManager.default.removeItem(at: destination)
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            problem = "Could not initialize M4A audio exporter."
            return
        }
        notice = "Exporting M4A audio…"
        do {
            try await session.export(to: destination, as: .m4a)
            problem = nil
            notice = "Exported audio to \(destination.lastPathComponent)."
            log.info("Audio exported to \(destination.path)")
        } catch {
            problem = "Failed to export M4A audio: \(error.localizedDescription)"
            log.error("Failed to export M4A audio: \(error.localizedDescription)")
        }
    }

    private func saveFile(suggestedName: String, contentType: UTType, contents: String) {
        let panel = NSSavePanel()
        panel.title = "Export Transcript"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [contentType]
        NSApp.activate()
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self, response == .OK, let targetURL = panel.url else { return }
                do {
                    try contents.write(to: targetURL, atomically: true, encoding: .utf8)
                    self.problem = nil
                    self.notice = "Exported to \(targetURL.lastPathComponent)."
                    log.info("Transcript exported to \(targetURL.path)")
                } catch {
                    self.problem = "Failed to export transcript: \(error.localizedDescription)"
                    log.error("Failed to export transcript: \(error.localizedDescription)")
                }
            }
        }
    }

    func isBusy(_ entry: SavedTranscript) -> Bool {
        guard let busySession else { return false }
        return Self.normalizedDirectory(entry.session) == Self.normalizedDirectory(busySession)
    }

    var trashableUnstarred: [SavedTranscript] {
        transcripts(matching: .unstarred).filter { !isBusy($0) }
    }

    func moveUnstarredToTrash(confirmedIDs: Set<SavedTranscript.ID>) {
        reload()
        guard problem == nil else { return }
        let candidates = trashableUnstarred.filter { confirmedIDs.contains($0.id) }
        guard !candidates.isEmpty else {
            notice = "No unstarred transcripts are available to move."
            return
        }

        var movedCount = 0
        var firstError: Error?
        for entry in candidates {
            do {
                _ = try trashFile(entry)
                movedCount += 1
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        reload()
        notice = movedCount == 1 ? "1 transcript moved to the Trash." : "\(movedCount) transcripts moved to the Trash."
        log.info("Moved \(movedCount) unstarred transcript(s) to Trash")
        if let firstError {
            let failedCount = candidates.count - movedCount
            log.error("Failed to move \(failedCount) transcript(s) to Trash: \(firstError.localizedDescription)")
            problem = "\(movedCount) moved to the Trash. \(failedCount) could not be moved. \(firstError.localizedDescription)"
        }
    }

    @discardableResult
    func moveToTrash(_ entry: SavedTranscript) -> URL? {
        guard !isBusy(entry) else {
            problem = "This session is still being recorded or transcribed."
            return nil
        }
        do {
            guard entries.contains(where: { $0.id == entry.id }) else {
                throw CaptureError("This transcript is no longer in the library.")
            }
            let trashed = try trashFile(entry)
            reload()
            notice = "Transcript moved to Trash."
            return trashed
        } catch {
            problem = "Could not move the transcript to Trash. \(error.localizedDescription)"
            return nil
        }
    }

    private func trashFile(_ entry: SavedTranscript) throws -> URL? {
        contentCache.removeValue(forKey: entry.url)
        var trashed: NSURL?
        try FileManager.default.trashItem(at: entry.url, resultingItemURL: &trashed)
        Task { [searchIndex] in
            await searchIndex.removeDocument(url: entry.url)
        }
        return trashed as URL?
    }

    func reveal(_ entry: SavedTranscript) {
        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
    }

    static func plainText(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?m)^\[(?:\d+:)?\d{2}:\d{2}(?:[.,]\d+)?\][ \t]*"#, with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Subtitle & Unified Timeline Formatters

    struct TranscriptCue: Equatable {
        let startSeconds: TimeInterval
        let speaker: String?
        let text: String
    }

    static func parseCues(from raw: String, speaker: String? = nil) -> [TranscriptCue] {
        var cues: [TranscriptCue] = []
        var lastTimestamp: TimeInterval = 0
        let lines = raw.components(separatedBy: .newlines)
        let regex = try? NSRegularExpression(pattern: #"^\[(\d{2}):(\d{2}):(\d{2})\]\s*(.*)$"#)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, line != "No speech detected." else { continue }
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            if let match = regex?.firstMatch(in: line, range: nsRange),
               let hRange = Range(match.range(at: 1), in: line),
               let mRange = Range(match.range(at: 2), in: line),
               let sRange = Range(match.range(at: 3), in: line),
               let textRange = Range(match.range(at: 4), in: line) {
                let hours = Double(line[hRange]) ?? 0
                let mins = Double(line[mRange]) ?? 0
                let secs = Double(line[sRange]) ?? 0
                let start = hours * 3600 + mins * 60 + secs
                lastTimestamp = start
                let text = String(line[textRange]).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    cues.append(TranscriptCue(startSeconds: start, speaker: speaker, text: text))
                }
            } else {
                cues.append(TranscriptCue(startSeconds: lastTimestamp, speaker: speaker, text: line))
            }
        }
        return cues
    }

    static func srtContent(from raw: String) -> String {
        let cues = parseCues(from: raw)
        guard !cues.isEmpty else { return "" }
        return cues.enumerated().map { index, cue in
            let end = index + 1 < cues.count
                ? max(cue.startSeconds + 0.5, cues[index + 1].startSeconds)
                : cue.startSeconds + 5.0
            return "\(index + 1)\n\(formatSubtitleTime(cue.startSeconds, separator: ",")) --> \(formatSubtitleTime(end, separator: ","))\n\(cue.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    static func vttContent(from raw: String) -> String {
        let cues = parseCues(from: raw)
        guard !cues.isEmpty else { return "WEBVTT\n" }
        let body = cues.enumerated().map { index, cue in
            let end = index + 1 < cues.count
                ? max(cue.startSeconds + 0.5, cues[index + 1].startSeconds)
                : cue.startSeconds + 5.0
            return "\(formatSubtitleTime(cue.startSeconds, separator: ".")) --> \(formatSubtitleTime(end, separator: "."))\n\(cue.text)"
        }.joined(separator: "\n\n")
        return "WEBVTT\n\n\(body)\n"
    }

    static func mergedTimeline(systemRaw: String?, microphoneRaw: String?) -> String {
        var allCues: [TranscriptCue] = []
        if let systemRaw {
            allCues.append(contentsOf: parseCues(from: systemRaw, speaker: "System"))
        }
        if let microphoneRaw {
            allCues.append(contentsOf: parseCues(from: microphoneRaw, speaker: "You"))
        }
        let sorted = allCues.enumerated().sorted { lhs, rhs in
            if lhs.element.startSeconds != rhs.element.startSeconds {
                return lhs.element.startSeconds < rhs.element.startSeconds
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        return sorted.map { cue in
            let stamp = formatHMS(cue.startSeconds)
            if let speaker = cue.speaker {
                return "[\(stamp)] **\(speaker):** \(cue.text)"
            }
            return "[\(stamp)] \(cue.text)"
        }.joined(separator: "\n")
    }

    private static func formatHMS(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private static func formatSubtitleTime(_ seconds: TimeInterval, separator: String) -> String {
        let clamped = max(0, seconds)
        let totalMillis = Int((clamped * 1000).rounded())
        let millis = totalMillis % 1000
        let totalSeconds = totalMillis / 1000
        let secs = totalSeconds % 60
        let mins = (totalSeconds / 60) % 60
        let hours = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d%@%03d", hours, mins, secs, separator, millis)
    }

    private static func normalizedDirectory(_ url: URL) -> URL {
        URL(fileURLWithPath: url.resolvingSymlinksInPath().standardizedFileURL.path, isDirectory: true)
    }

    private func preview(of url: URL) -> String {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: 512) ?? Data()
            return Self.plainText(String(decoding: data, as: UTF8.self))
                .replacingOccurrences(of: "\n", with: " ")
        } catch {
            return "Unable to read this transcript."
        }
    }
}
