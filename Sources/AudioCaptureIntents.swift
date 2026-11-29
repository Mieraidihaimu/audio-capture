import AppIntents
import Foundation

// MARK: - Start Recording Intent

struct StartRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Audio Recording"
    static let description = IntentDescription("Starts recording system or microphone audio in Audio Capture.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let recorder = Recorder.shared
        if recorder.phase == .ready {
            if recorder.source == .application && recorder.selectedApp == nil {
                recorder.source = .system
            }
            recorder.start()
        }
        return .result()
    }
}

// MARK: - Stop Recording Intent

struct StopRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Audio Recording"
    static let description = IntentDescription("Stops the active audio recording and saves it.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let recorder = Recorder.shared
        if recorder.phase == .recording {
            recorder.stop()
        }
        return .result()
    }
}

// MARK: - Toggle Dictation Intent

struct ToggleDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Dictation"
    static let description = IntentDescription("Starts or stops push-to-talk dictation.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let recorder = Recorder.shared
        recorder.toggleDictation()
        return .result()
    }
}

// MARK: - Get Latest Transcript Intent

struct GetLatestTranscriptIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Latest Transcript"
    static let description = IntentDescription("Returns the text of the latest transcript in the library.")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Include Timestamps", default: false)
    var includeTimestamps: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let recorder = Recorder.shared
        recorder.transcriptLibrary.reload()
        guard let latest = recorder.transcriptLibrary.entries.first else {
            return .result(value: "")
        }
        let rawContent = (try? recorder.transcriptLibrary.content(of: latest)) ?? ""
        let text = includeTimestamps ? rawContent : TranscriptLibrary.plainText(rawContent)
        return .result(value: text)
    }
}

// MARK: - Summarize Latest Meeting Intent

enum BriefStyleAppEnum: String, AppEnum {
    case executiveBrief = "Executive Brief"
    case oneOnOne = "1:1 Sync"
    case engineeringStandup = "Engineering Standup"
    case scratchpadExpansion = "Scratchpad Expansion"

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Brief Style")
    static let caseDisplayRepresentations: [BriefStyleAppEnum: DisplayRepresentation] = [
        .executiveBrief: "Executive Brief",
        .oneOnOne: "1:1 Sync",
        .engineeringStandup: "Engineering Standup",
        .scratchpadExpansion: "Scratchpad Expansion"
    ]

    var template: BriefTemplate {
        BriefTemplate(rawValue: rawValue) ?? .executiveBrief
    }
}

struct SummarizeLatestMeetingIntent: AppIntent {
    static let title: LocalizedStringResource = "Summarize Latest Meeting"
    static let description = IntentDescription("Generates or returns an on-device Markdown meeting brief for the latest recording.")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Style", default: .executiveBrief)
    var style: BriefStyleAppEnum

    @Parameter(title: "Regenerate", default: false)
    var regenerate: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let recorder = Recorder.shared
        let library = recorder.transcriptLibrary
        library.reload()
        guard let latest = library.entries.first else {
            return .result(value: "")
        }

        let inputs = library.briefInputs(for: latest.session, fallbackEntry: latest)
        let template = style.template
        if !regenerate,
           let cached = library.brief(for: latest.session),
           cached.transcriptHash == inputs.hash,
           cached.template == template {
            return .result(value: MeetingBriefFormatter.markdown(
                for: cached,
                title: latest.source,
                date: latest.date,
                sessionName: latest.session.lastPathComponent
            ))
        }

        let brief = try await MeetingIntelligenceService.shared.generateBrief(
            session: latest.session,
            transcript: inputs.transcript,
            scratchpadContext: inputs.scratchpadContext,
            template: template,
            allowShortTranscript: true
        )
        try library.saveBrief(brief, for: latest.session)
        return .result(value: MeetingBriefFormatter.markdown(
            for: brief,
            title: latest.source,
            date: latest.date,
            sessionName: latest.session.lastPathComponent
        ))
    }
}

// MARK: - App Shortcuts Provider

struct AudioCaptureShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartRecordingIntent(),
            phrases: [
                "Start recording in \(.applicationName)",
                "Start audio recording in \(.applicationName)"
            ],
            shortTitle: "Start Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: StopRecordingIntent(),
            phrases: [
                "Stop recording in \(.applicationName)",
                "Stop audio recording in \(.applicationName)"
            ],
            shortTitle: "Stop Recording",
            systemImageName: "stop.circle"
        )
        AppShortcut(
            intent: ToggleDictationIntent(),
            phrases: [
                "Toggle dictation in \(.applicationName)",
                "Dictate in \(.applicationName)"
            ],
            shortTitle: "Toggle Dictation",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: GetLatestTranscriptIntent(),
            phrases: [
                "Get latest transcript in \(.applicationName)",
                "Get the latest transcript in \(.applicationName)"
            ],
            shortTitle: "Get Latest Transcript",
            systemImageName: "doc.text"
        )
        AppShortcut(
            intent: SummarizeLatestMeetingIntent(),
            phrases: [
                "Summarize latest meeting in \(.applicationName)",
                "Create meeting brief in \(.applicationName)"
            ],
            shortTitle: "Summarize Latest Meeting",
            systemImageName: "sparkles"
        )
    }
}
