import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import os

private let log = Logger(subsystem: "AudioCapture", category: "Recorder")

enum CaptureSource: String, CaseIterable, Identifiable {
    case application = "Selected app"
    case system = "All output · Core Audio"
    case screenKit = "ScreenCaptureKit"

    var id: Self { self }
}

@MainActor
final class Recorder: ObservableObject {
    static let shared = Recorder()

    enum Phase { case ready, starting, recording, stopping, choosingSession, transcribing }

    @Published var source: CaptureSource {
        didSet { UserDefaults.standard.set(source.rawValue, forKey: "captureSource") }
    }
    @Published var selectedApp: String?
    @Published var includeMic: Bool {
        didSet { UserDefaults.standard.set(includeMic, forKey: "includeMicrophone") }
    }
    @Published var autoTranscribe: Bool {
        didSet { UserDefaults.standard.set(autoTranscribe, forKey: "transcribeAfterRecording") }
    }
    @Published var autoPasteDictation: Bool {
        didSet { UserDefaults.standard.set(autoPasteDictation, forKey: "autoPasteDictation") }
    }
    @Published var whisperModel: WhisperModelChoice {
        didSet { UserDefaults.standard.set(whisperModel.rawValue, forKey: "whisperModel") }
    }
    @Published var transcriptionLanguage: TranscriptionLanguage? {
        didSet { UserDefaults.standard.set(transcriptionLanguage?.code, forKey: "transcriptionLanguage") }
    }
    @Published var autoGenerateBrief: Bool {
        didSet { UserDefaults.standard.set(autoGenerateBrief, forKey: "autoGenerateBrief") }
    }
    @Published var defaultBriefTemplate: BriefTemplate {
        didSet { UserDefaults.standard.set(defaultBriefTemplate.rawValue, forKey: "defaultBriefTemplate") }
    }

    @Published private(set) var phase = Phase.ready
    @Published private(set) var apps: [AudioApplication] = []
    @Published private(set) var appListProblem: String?
    @Published private(set) var status: String?
    @Published private(set) var problem: String? {
        didSet { problemSettings = nil }
    }
    /// The System Settings pane that resolves `problem`. Set it after `problem`.
    @Published private(set) var problemSettings: PrivacyPane?
    @Published private(set) var lastSession: URL?
    @Published private(set) var systemReading = TrackReading()
    @Published private(set) var micReading = TrackReading()
    @Published private(set) var elapsed = Duration.zero
    @Published private(set) var transcriptionStage: String?
    @Published private(set) var transcriptionProblem: String?
    @Published private(set) var isDictating = false
    @Published private(set) var dictationKey: DictationKey
    @Published private(set) var shortcutProblem: String?
    @Published private(set) var captureShortcutProblem: String?
    @Published private(set) var bookmarkShortcutProblem: String?
    @Published private(set) var activeBookmarks: [SessionBookmark] = []

    let scratchpadModel = ScratchpadModel.shared
    let scratchpadWindow = ScratchpadWindowController.shared

    private var monitor: Task<Void, Never>?
    private var transcription: Task<Void, Never>?
    private var dictationShortcut: DictationShortcut?
    private var captureShortcut: CaptureShortcut?
    private var bookmarkShortcut: BookmarkShortcut?
    private var readSystem: (() -> TrackReading)?
    private var stopSystem: (() async -> String?)?
    private var mic: MicrophoneInput?
    private var folder: URL?

    private static let supportFolder = URL.applicationSupportDirectory
        .appendingPathComponent("Audio Capture", isDirectory: true)
    private static let recordingsFolder = supportFolder.appendingPathComponent("Recordings", isDirectory: true)
    private static let dictationKeyPreference = "AudioCapture.dictationKey"

    private let recordings = recordingsFolder
    private let transcriber = SessionTranscriber()
    let transcriptLibrary = TranscriptLibrary(recordings: recordingsFolder)
    private let dictationOverlay = DictationOverlayController()
    private let cancelMonitor = DictationCancelMonitor()
    private var shortcutHeld = false
    private var startAttempt = 0
    private var requestedAccessibility = false

    var canStart: Bool { phase == .ready && (source != .application || selectedApp != nil) }
    var activeDictationKey: DictationKey? { dictationShortcut?.key }

    init() {
        let defaults = UserDefaults.standard
        source = defaults.string(forKey: "captureSource").flatMap(CaptureSource.init(rawValue:)) ?? .system
        includeMic = defaults.object(forKey: "includeMicrophone") as? Bool ?? true
        autoTranscribe = defaults.object(forKey: "transcribeAfterRecording") as? Bool ?? true
        autoPasteDictation = defaults.object(forKey: "autoPasteDictation") as? Bool ?? true
        whisperModel = defaults.string(forKey: "whisperModel").flatMap(WhisperModelChoice.init(rawValue:))
            ?? .bundledBase
        transcriptionLanguage = defaults.string(forKey: "transcriptionLanguage").flatMap(TranscriptionLanguage.init(code:))
        autoGenerateBrief = defaults.object(forKey: "autoGenerateBrief") as? Bool ?? true
        defaultBriefTemplate = defaults.string(forKey: "defaultBriefTemplate").flatMap(BriefTemplate.init(rawValue:))
            ?? .executiveBrief
        dictationKey = defaults.string(forKey: Self.dictationKeyPreference).flatMap(DictationKey.init(rawValue:))
            ?? .optionSpace
    }

    func installDictationShortcut() {
        installCaptureShortcut()
        installBookmarkShortcut()
        // Try the saved choice first, then fall back for this launch if it is unavailable.
        let preferred = dictationKey
        if !registerDictationKey(preferred),
           let alternate = DictationKey.allCases.first(where: { $0 != preferred }),
           !registerDictationKey(alternate) {
            shortcutProblem = "No dictation shortcut is available. Choose another shortcut or retry."
        }
    }

    func installCaptureShortcut() {
        guard captureShortcut == nil else { return }
        do {
            captureShortcut = try CaptureShortcut { [weak self] in
                self?.toggleRecording()
            }
            captureShortcutProblem = nil
        } catch {
            captureShortcutProblem = error.localizedDescription
        }
    }

    func installBookmarkShortcut() {
        guard bookmarkShortcut == nil else { return }
        do {
            bookmarkShortcut = try BookmarkShortcut { [weak self] in
                self?.handleBookmarkHotkey()
            }
            bookmarkShortcutProblem = nil
        } catch {
            bookmarkShortcutProblem = error.localizedDescription
        }
    }

    func handleBookmarkHotkey() {
        guard phase == .recording else {
            log.info("Bookmark hotkey pressed while not recording")
            return
        }
        _ = addBookmark()
    }

    @discardableResult
    func addBookmark(label: String? = nil) -> SessionBookmark? {
        guard phase == .recording else { return nil }
        let currentSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let bookmark = SessionBookmark(timestamp: currentSeconds, label: label)
        activeBookmarks.append(bookmark)
        log.info("Added bookmark at \(bookmark.formattedTimestamp)")

        if let folder {
            saveBookmarks(to: folder)
        }

        BookmarkHUDController.shared.show(timestamp: bookmark.formattedTimestamp, label: label)
        postVoiceOverAnnouncement("Moment bookmarked at \(bookmark.formattedTimestamp)")
        return bookmark
    }

    private func saveBookmarks(to sessionFolder: URL) {
        do {
            try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
            let jsonURL = sessionFolder.appendingPathComponent("bookmarks.json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(activeBookmarks)
            try data.write(to: jsonURL, options: .atomic)
            log.info("Bookmarks saved to \(sessionFolder.lastPathComponent, privacy: .public)")
        } catch {
            log.error("Failed to save bookmarks.json: \(error.localizedDescription)")
        }
    }

    func toggleRecording() {
        switch phase {
        case .ready:
            if canStart {
                start()
            } else {
                problem = "Select an application to record, or choose another capture source."
            }
        case .recording:
            if !isDictating {
                stop()
            }
        default:
            break
        }
    }

    func changeDictationKey(_ key: DictationKey) {
        guard phase == .ready, registerDictationKey(key) else { return }
        UserDefaults.standard.set(key.rawValue, forKey: Self.dictationKeyPreference)
    }

    private func registerDictationKey(_ key: DictationKey) -> Bool {
        if dictationShortcut?.key == key {
            shortcutProblem = nil
            return true
        }
        do {
            dictationShortcut = try DictationShortcut(
                key: key,
                onPress: { [weak self] in self?.beginShortcutDictation(key) },
                onRelease: { [weak self] in self?.endShortcutDictation() }
            )
            dictationKey = key
            shortcutProblem = nil
            return true
        } catch {
            shortcutProblem = error.localizedDescription
            return false
        }
    }

    private func beginShortcutDictation(_ key: DictationKey) {
        guard phase == .ready else { return }
        shortcutHeld = true
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        start(dictation: true, shortcut: key)
    }

    private func endShortcutDictation() {
        guard shortcutHeld else { return }
        shortcutHeld = false
        if phase == .recording, isDictating { stop() }
    }

    func toggleDictation() {
        switch phase {
        case .ready:
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            start(dictation: true)
        case .recording where isDictating:
            stop()
        case .transcribing where isDictating:
            cancelDictation()
        default:
            break
        }
    }

    func cancelDictation() {
        guard isDictating || phase == .transcribing else { return }
        log.info("Canceling dictation")
        shortcutHeld = false
        cancelMonitor.stop()
        dictationOverlay.hide()
        postVoiceOverAnnouncement("Dictation canceled")

        if phase == .transcribing {
            if let transcription, !transcription.isCancelled {
                transcription.cancel()
                transcriptionStage = "Canceling transcription…"
            }
            status = "Dictation canceled."
            return
        }

        if phase == .recording {
            isDictating = false
            phase = .stopping
            let sessionFolder = folder
            self.folder = nil
            Task {
                monitor?.cancel()
                monitor = nil
                _ = mic?.stop()
                mic = nil
                readSystem = nil
                stopSystem = nil
                if let sessionFolder {
                    try? FileManager.default.removeItem(at: sessionFolder)
                }
                phase = .ready
                status = "Dictation canceled."
                problem = nil
                transcriptLibrary.busySession = nil
                transcriptLibrary.reload()
            }
            return
        }

        if phase == .starting {
            isDictating = false
            phase = .ready
            status = "Dictation canceled."
            return
        }
    }

    func refreshApps() {
        guard phase == .ready else { return }
        do {
            let available = try audioApplications()
            apps = available.filter { $0.playing || $0.id == selectedApp }
            if !apps.contains(where: { $0.id == selectedApp }) { selectedApp = nil }
            appListProblem = nil
        } catch {
            apps = []
            selectedApp = nil
            appListProblem = error.localizedDescription
        }
    }

    func start() {
        start(dictation: false)
    }

    private func start(dictation: Bool, shortcut: DictationKey? = nil) {
        guard phase == .ready, dictation || canStart else { return }
        log.debug("Phase → starting (dictation=\(dictation), source=\(self.source.rawValue))")
        phase = .starting
        startAttempt += 1
        let attempt = startAttempt
        isDictating = dictation
        status = nil
        problem = nil
        transcriptionProblem = nil
        systemReading = TrackReading()
        micReading = TrackReading()
        elapsed = .zero
        if dictation {
            dictationOverlay.show(shortcut: shortcut)
            cancelMonitor.start { [weak self] in
                self?.cancelDictation()
            }
        }

        Task {
            do {
                if dictation || includeMic { try await MicrophoneInput.authorize() }
                if !dictation, source != .screenKit { try await SystemAudioPermission.authorize() }
                // Dictation may have been canceled while a permission prompt was open.
                guard phase == .starting, startAttempt == attempt else { return }
                if let shortcut, !shortcutHeld {
                    status = "Hold \(shortcut.name) again to dictate."
                    isDictating = false
                    phase = .ready
                    dictationOverlay.hide()
                    cancelMonitor.stop()
                    return
                }
                let folder = try makeSessionFolder()
                self.folder = folder
                activeBookmarks = []
                if !dictation {
                    scratchpadModel.startSession(folder: folder)
                }
                transcriptLibrary.busySession = folder
                if !dictation {
                    let systemURL = RecordingTrack.system.audioURL(in: folder)
                    switch source {
                    case .screenKit:
                        let input = ScreenAudioInput()
                        readSystem = { input.reading }
                        stopSystem = { await input.stop() }
                        try await input.start(url: systemURL)
                    case .application, .system:
                        var processes: [AudioObjectID]?
                        if source == .application {
                            guard let app = try audioApplications().first(where: { $0.id == selectedApp }) else {
                                throw CaptureError("The selected app disconnected from Core Audio. Play audio in it and refresh the list.")
                            }
                            processes = app.processes
                        }
                        let tap = ProcessTap()
                        readSystem = { tap.reading }
                        stopSystem = { await Task.detached { tap.stop() }.value }
                        let selection = processes
                        try await Task.detached(priority: .userInitiated) {
                            try tap.start(processes: selection, url: systemURL)
                        }.value
                    }
                }
                if dictation || includeMic {
                    let input = MicrophoneInput()
                    mic = input
                    try input.start(url: RecordingTrack.microphone.audioURL(in: folder))
                }

                phase = .recording
                log.info("Recording started")
                if dictation {
                    dictationOverlay.update(level: 0, isStarting: false)
                    postVoiceOverAnnouncement("Dictation listening")
                } else {
                    postVoiceOverAnnouncement("Audio recording started")
                }
                startMonitor()
            } catch {
                guard phase == .starting, startAttempt == attempt else { return }
                log.error("Start failed: \(error.localizedDescription)")
                await finish(reason: error.localizedDescription)
                problemSettings = (error as? CaptureError)?.settings
            }
        }
    }

    func stop() {
        guard phase == .recording else { return }
        log.info("Recording stopping")
        shortcutHeld = false
        let dictation = isDictating
        if dictation {
            dictationOverlay.showTranscribing()
            postVoiceOverAnnouncement("Transcribing dictation")
        } else {
            dictationOverlay.hide()
        }
        phase = .stopping
        Task {
            await finish(transcribeAfterSaving: dictation || autoTranscribe, copyToClipboard: dictation)
        }
    }

    func quit() {
        cancelMonitor.stop()
        dictationOverlay.hide()
        captureShortcut = nil
        bookmarkShortcut = nil
        switch phase {
        case .ready:
            NSApp.terminate(nil)
        case .recording:
            phase = .stopping
            Task {
                await finish()
                NSApp.terminate(nil)
            }
        case .starting, .stopping, .choosingSession, .transcribing:
            break
        }
    }

    func showRecordings() {
        do {
            try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
            NSWorkspace.shared.open(recordings)
        } catch {
            problem = error.localizedDescription
        }
    }

    func showLastSession() {
        if let lastSession { NSWorkspace.shared.open(lastSession) }
    }

    func chooseSessionToTranscribe() {
        guard phase == .ready else { return }
        phase = .choosingSession
        let panel = NSOpenPanel()
        panel.title = "Choose a Recording Session"
        panel.message = "Select a folder containing system.caf or microphone.caf."
        panel.prompt = "Transcribe"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = lastSession ?? recordings
        NSApp.activate()
        panel.begin { [weak self] response in
            guard let self else { return }
            phase = .ready
            if response == .OK, let session = panel.url {
                problem = nil
                status = nil
                transcribe(session: session)
            }
        }
    }

    func cancelTranscription() {
        guard let transcription, !transcription.isCancelled else { return }
        if isDictating {
            cancelDictation()
            return
        }
        transcription.cancel()
        transcriptionStage = "Canceling transcription…"
    }

    private func transcribe(session: URL, copyToClipboard: Bool = false) {
        log.info("Transcribe requested for \(session.lastPathComponent, privacy: .public)")
        phase = .transcribing
        transcriptLibrary.busySession = session
        transcriptionProblem = nil
        transcriptionStage = "Preparing transcription…"
        if isDictating {
            dictationOverlay.showTranscribing(stage: "Transcribing…")
        }
        transcription = Task {
            defer {
                transcription = nil
                transcriptionStage = nil
                phase = .ready
                transcriptLibrary.busySession = nil
                transcriptLibrary.rememberSession(session)
                if isDictating {
                    dictationOverlay.hide()
                    cancelMonitor.stop()
                    isDictating = false
                }
            }
            do {
                let summary = try await transcriber.transcribe(session: session, modelChoice: whisperModel,
                                                                language: transcriptionLanguage) { [weak self] stage in
                    if self?.transcription?.isCancelled == false {
                        self?.transcriptionStage = stage
                        if self?.isDictating == true {
                            self?.dictationOverlay.updateStage(stage)
                        }
                    }
                }
                try Task.checkCancellation()
                lastSession = session
                switch summary.savedCount {
                case 0 where summary.errors.isEmpty:
                    status = "This session already has transcripts."
                case 1:
                    status = "Transcript saved."
                case 2...:
                    status = "\(summary.savedCount) transcripts saved."
                default:
                    status = nil
                }
                if !summary.errors.isEmpty {
                    transcriptionProblem = summary.errors.joined(separator: " ")
                } else if copyToClipboard {
                    let speech = summary.microphoneText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if speech.isEmpty {
                        status = "No speech detected."
                    } else {
                        if isDictating {
                            dictationOverlay.hide()
                            cancelMonitor.stop()
                        }
                        await insertDictationText(speech)
                    }
                } else {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    if summary.savedCount > 0, autoGenerateBrief {
                        scheduleAutoBrief(for: session, template: defaultBriefTemplate)
                    }
                }
            } catch {
                if Task.isCancelled {
                    status = isDictating ? "Dictation canceled." : "Transcription canceled."
                } else {
                    transcriptionProblem = error.localizedDescription
                }
            }
        }
    }

    private func scheduleAutoBrief(for session: URL, template: BriefTemplate) {
        guard MeetingIntelligenceService.shared.modelAvailability().isAvailable else { return }
        let library = transcriptLibrary
        Task.detached(priority: .utility) {
            // Brief thermal/ANE cooldown after WhisperKit transcription finishes.
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            let inputs = await MainActor.run {
                library.briefInputs(for: session)
            }
            guard !inputs.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            do {
                let brief = try await MeetingIntelligenceService.shared.generateBrief(
                    session: session,
                    transcript: inputs.transcript,
                    scratchpadContext: inputs.scratchpadContext,
                    template: template,
                    allowShortTranscript: false
                )
                try await MainActor.run {
                    try library.saveBrief(brief, for: session)
                }
            } catch MeetingIntelligenceError.transcriptTooShort {
                log.info("Skipped auto-brief for short transcript in \(session.lastPathComponent, privacy: .public)")
            } catch {
                log.error("Auto-brief failed for \(session.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            }
        }
    }

    private func makeSessionFolder() throws -> URL {
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let name = "\(formatter.string(from: .now))_\(UUID().uuidString.prefix(8))"
        let folder = recordings.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return folder
    }

    private func startMonitor() {
        let start = ContinuousClock.now
        monitor = Task { [weak self] in
            while let self, !Task.isCancelled {
                systemReading = readSystem?() ?? TrackReading()
                micReading = mic?.reading ?? TrackReading()
                if isDictating { dictationOverlay.update(level: micReading.level, isStarting: false) }
                elapsed = start.duration(to: .now)
                if !isDictating {
                    scratchpadModel.updateElapsed(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
                }
                if let error = systemReading.error ?? micReading.error {
                    phase = .stopping
                    Task { await finish(reason: error) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func finish(
        reason: String? = nil, transcribeAfterSaving: Bool = false, copyToClipboard: Bool = false
    ) async {
        phase = .stopping
        shortcutHeld = false
        monitor?.cancel()
        monitor = nil

        let silence = silenceWarning(system: readSystem?(), microphone: mic?.reading)
        let micError = mic?.stop()
        let systemError = await stopSystem?()
        mic = nil
        readSystem = nil
        stopSystem = nil

        var errors = [reason, micError, systemError].compactMap { $0 }
        var savedSession: URL?
        if let folder {
            if !isDictating {
                if !activeBookmarks.isEmpty {
                    saveBookmarks(to: folder)
                }
                scratchpadModel.finishSession()
            }
            do {
                let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                let audioFiles = files.filter { $0.hasSuffix(".caf") }
                if audioFiles.isEmpty {
                    try FileManager.default.removeItem(at: folder)
                    status = errors.isEmpty ? "No audio samples were saved." : nil
                } else {
                    savedSession = folder
                    lastSession = folder
                    status = errors.isEmpty ? "Recording saved." : "Audio captured before the error was kept."
                    if errors.isEmpty && !isDictating {
                        postVoiceOverAnnouncement("Audio recording saved")
                    }
                }
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        self.folder = nil
        if !errors.isEmpty {
            log.error("Recording finished with errors: \(errors.joined(separator: "; "))")
        } else {
            log.info("Recording finished successfully (saved=\(savedSession?.lastPathComponent ?? "none", privacy: .public))")
        }
        problem = NSOrderedSet(array: errors).array.compactMap { $0 as? String }.joined(separator: " ")
        if problem?.isEmpty == true { problem = nil }
        if errors.isEmpty, savedSession != nil, let silence {
            problem = silence.message
            problemSettings = silence.settings
        }

        if transcribeAfterSaving, let savedSession, errors.isEmpty {
            transcribe(session: savedSession, copyToClipboard: copyToClipboard)
        } else {
            if isDictating {
                dictationOverlay.hide()
                cancelMonitor.stop()
                isDictating = false
            }
            phase = .ready
            transcriptLibrary.busySession = nil
            transcriptLibrary.reload()
        }
    }

    private func silenceWarning(
        system: TrackReading?, microphone: TrackReading?
    ) -> (message: String, settings: PrivacyPane)? {
        if microphone?.isSilent == true {
            return ("The microphone recorded only silence. Check that it is not muted and that Audio Capture has microphone access.",
                    .microphone)
        }
        if system?.isSilent == true, source != .screenKit, SystemAudioPermission.current != .granted {
            return ("System audio recorded only silence. If something was playing, allow Audio Capture to record system audio.",
                    .systemAudio)
        }
        return nil
    }

    private func insertDictationText(_ speech: String) async {
        let pasteboard = NSPasteboard.general
        let canPaste = autoPasteDictation && AccessibilityPermission.isGranted
        let savedClipboard = canPaste ? snapshotClipboard() : []

        pasteboard.clearContents()
        guard pasteboard.setString(speech, forType: .string) else {
            transcriptionProblem = "Transcript saved. Could not copy it to the clipboard."
            return
        }

        if !autoPasteDictation {
            status = "Dictation copied to clipboard."
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            postVoiceOverAnnouncement("Dictation copied to clipboard")
            return
        }

        // Without Accessibility access macOS drops the simulated ⌘V, so keep the text on the clipboard.
        guard canPaste else {
            status = "Dictation copied. Press ⌘V to paste it."
            problem = "Allow Accessibility access to paste dictation automatically."
            problemSettings = .accessibility
            postVoiceOverAnnouncement("Dictation copied to clipboard")
            if !requestedAccessibility {
                requestedAccessibility = true
                AccessibilityPermission.request()
            }
            return
        }

        status = "Dictation inserted."
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        postVoiceOverAnnouncement("Dictation inserted")

        // Simulate ⌘V (Command-V) via CGEvent posted to .cghidEventTap to insert directly into active application
        simulatePaste()

        let expectedChangeCount = pasteboard.changeCount

        // Delay before restoring original clipboard so the target app has time to read the pasteboard
        try? await Task.sleep(for: .milliseconds(200))

        // Restore original clipboard content if the user has not copied anything new in the meantime
        if pasteboard.changeCount == expectedChangeCount {
            restoreClipboard(savedClipboard)
            log.info("Restored original clipboard contents")
        }
    }

    private func simulatePaste() {
        let keyCode = CGKeyCode(0x09) // kVK_ANSI_V
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            log.error("Failed to create CGEvent for Command-V paste")
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        log.info("Simulated ⌘V CGEvent posted to cghidEventTap")
    }

    private func snapshotClipboard() -> [SavedClipboardItem] {
        let pasteboard = NSPasteboard.general
        if let items = pasteboard.pasteboardItems, !items.isEmpty {
            return items.map { SavedClipboardItem(item: $0) }
        } else if let string = pasteboard.string(forType: .string), !string.isEmpty {
            return [SavedClipboardItem(string: string)]
        }
        return []
    }

    private func restoreClipboard(_ savedItems: [SavedClipboardItem]) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if !savedItems.isEmpty {
            let pbItems = savedItems.map { $0.toPasteboardItem() }
            pasteboard.writeObjects(pbItems)
        }
    }

    private func postVoiceOverAnnouncement(_ text: String) {
        guard let app = NSApp else { return }
        NSAccessibility.post(
            element: app,
            notification: .announcementRequested,
            userInfo: [
                NSAccessibility.NotificationUserInfoKey.announcement: text,
                NSAccessibility.NotificationUserInfoKey.priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }
}

private struct SavedClipboardItem {
    let entries: [(NSPasteboard.PasteboardType, Data)]
    let stringFallback: String?

    init(item: NSPasteboardItem) {
        var dict: [(NSPasteboard.PasteboardType, Data)] = []
        for type in item.types {
            if let data = item.data(forType: type) {
                dict.append((type, data))
            } else if type == .string, let str = item.string(forType: .string), let data = str.data(using: .utf8) {
                dict.append((type, data))
            } else if let plist = item.propertyList(forType: type),
                      let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                dict.append((type, data))
            }
        }
        self.entries = dict
        self.stringFallback = item.string(forType: .string)
    }

    init(string: String) {
        self.entries = string.data(using: .utf8).map { [(.string, $0)] } ?? []
        self.stringFallback = string
    }

    func toPasteboardItem() -> NSPasteboardItem {
        let pbItem = NSPasteboardItem()
        var added = false
        for (type, data) in entries {
            if pbItem.setData(data, forType: type) {
                added = true
            }
        }
        if !added, let stringFallback {
            pbItem.setString(stringFallback, forType: .string)
        }
        return pbItem
    }
}
