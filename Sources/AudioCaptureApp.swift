import SwiftUI

@main
struct AudioCaptureApp: App {
    @NSApplicationDelegateAdaptor(CaptureAppDelegate.self) private var appDelegate
    @State private var selectedTranscript: SavedTranscript.ID?
    @State private var transcriptFilter = TranscriptFilter.all

    private var recorder: Recorder { appDelegate.recorder }
    private var updater: UpdaterService { appDelegate.updater }

    var body: some Scene {
        MenuBarExtra {
            CapturePanel(recorder: recorder, selectedTranscript: $selectedTranscript, transcriptFilter: $transcriptFilter)
        } label: {
            CaptureStatusLabel(recorder: recorder)
        }
        .menuBarExtraStyle(.window)

        Settings {
            CaptureSettingsView(recorder: recorder, updater: updater)
        }

        Window("Transcripts", id: "transcripts") {
            TranscriptsView(library: recorder.transcriptLibrary, selection: $selectedTranscript, filter: $transcriptFilter)
        }
        .defaultSize(width: 860, height: 560)
        .defaultLaunchBehavior(.suppressed)

        Window("Audio Capture Setup", id: "onboarding") {
            OnboardingView()
        }
        .defaultSize(width: 520, height: 580)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(UserDefaults.standard.bool(forKey: "hasSeenOnboarding") ? .suppressed : .presented)
        .commands {
            AppHelpCommands()
        }
    }
}

private struct AppHelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Open Setup Guide…") {
                openWindow(id: "onboarding")
                NSApp.activate()
            }
            .keyboardShortcut("?", modifiers: .command)
        }
    }
}

@MainActor
private final class CaptureAppDelegate: NSObject, NSApplicationDelegate {
    let recorder = Recorder.shared
    let updater = UpdaterService()

    func applicationDidFinishLaunching(_ notification: Notification) {
        recorder.installDictationShortcut()
        recorder.installCaptureShortcut()
        recorder.installBookmarkShortcut()
        if !UserDefaults.standard.bool(forKey: "hasSeenOnboarding") {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

private struct CaptureStatusLabel: View {
    @ObservedObject var recorder: Recorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: statusIcon)
                .foregroundStyle(iconColor)
                .symbolEffect(.pulse, isActive: !reduceMotion && recorder.phase == .recording)
                .symbolEffect(.rotate, isActive: !reduceMotion && recorder.phase == .transcribing)
                .animation(.easeInOut(duration: 0.2), value: statusIcon)
                .animation(.easeInOut(duration: 0.2), value: iconColor)
            if recorder.phase == .recording {
                Text(elapsedTime)
                    .font(.caption.monospacedDigit())
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: recorder.phase)
        .accessibilityLabel(statusDescription)
    }

    private var statusIcon: String {
        if recorder.isDictating { return "mic.fill" }
        return switch recorder.phase {
        case .ready, .choosingSession: "waveform"
        case .starting, .recording, .stopping: "record.circle.fill"
        case .transcribing: "arrow.triangle.2.circlepath"
        }
    }

    private var iconColor: Color {
        switch recorder.phase {
        case .recording: .red
        case .transcribing: .accentColor
        default: .primary
        }
    }

    private var elapsedTime: String {
        let seconds = Int(recorder.elapsed.components.seconds)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private var statusDescription: String {
        if recorder.isDictating { return "Audio Capture dictating, \(elapsedTime) elapsed" }
        switch recorder.phase {
        case .ready, .choosingSession: return "Audio Capture"
        case .starting: return "Audio Capture starting"
        case .recording: return "Audio Capture recording, \(elapsedTime) elapsed"
        case .stopping: return "Audio Capture saving"
        case .transcribing: return "Audio Capture transcribing"
        }
    }
}

private struct CapturePanel: View {
    @ObservedObject var recorder: Recorder
    @Binding var selectedTranscript: SavedTranscript.ID?
    @Binding var transcriptFilter: TranscriptFilter
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            controls
            messages
            Divider()
            RecentTranscripts(library: recorder.transcriptLibrary, selection: $selectedTranscript, filter: $transcriptFilter)
        }
        .padding(14)
        .frame(width: 328)
        .onAppear {
            recorder.refreshApps()
            if !UserDefaults.standard.bool(forKey: "hasSeenOnboarding") {
                openSetupGuide()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Audio Capture").font(.headline)
            Spacer()
            if recorder.phase == .recording {
                Label(elapsedTime, systemImage: recorder.isDictating ? "mic.fill" : "record.circle.fill")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.red)
                    .accessibilityLabel("\(recorder.isDictating ? "Dictating" : "Recording"), \(elapsedTime) elapsed")
            }
            Button("Scratchpad", systemImage: "note.text") {
                recorder.scratchpadWindow.toggle()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .controlSize(.large)
            .help("Meeting Scratchpad")
            .accessibilityLabel("Meeting Scratchpad")

            Button("Settings", systemImage: "gearshape", action: showSettings)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.large)
                .help("Settings")
                .accessibilityLabel("Settings")
        }
    }

    private var elapsedTime: String {
        let seconds = Int(recorder.elapsed.components.seconds)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    @ViewBuilder private var controls: some View {
        switch recorder.phase {
        case .ready:
            VStack(alignment: .leading, spacing: 7) {
                sourceSwitcherPill

                HStack(spacing: 8) {
                    if recorder.canStart {
                        primaryButton("Start Recording", symbol: "record.circle", shortcut: CaptureShortcut.symbols, action: recorder.start)
                    } else {
                        primaryButton("Set Up Recording", symbol: "sliders.horizontal.3", action: openSetupGuide)
                    }
                    Button("Dictate", systemImage: "mic", action: recorder.toggleDictation)
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
                if let key = recorder.activeDictationKey {
                    Text("Hold \(key.symbols) to dictate")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Hold \(key.name) to dictate")
                } else {
                    Button("Dictation shortcut unavailable", systemImage: "exclamationmark.triangle",
                           action: showSettings)
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("Open Settings to change the dictation shortcut.")
                }
            }
        case .recording:
            if recorder.isDictating {
                primaryButton("Finish & Copy", symbol: "stop.fill", tint: .red, action: recorder.stop)
            } else {
                levels
                HStack(spacing: 8) {
                    primaryButton("Stop Recording", symbol: "stop.fill", shortcut: CaptureShortcut.symbols, tint: .red, action: recorder.stop)
                    Button {
                        recorder.scratchpadWindow.toggle()
                    } label: {
                        Label(recorder.scratchpadWindow.isVisible ? "Hide Notes" : "Scratchpad", systemImage: "note.text")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .help("Toggle Meeting Scratchpad")
                }

                HStack {
                    Button {
                        _ = recorder.addBookmark()
                    } label: {
                        Label("Bookmark Moment", systemImage: "bookmark")
                            .font(.caption)
                    }
                    .buttonStyle(.link)

                    Spacer()

                    Text(BookmarkShortcut.symbols)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 3.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
        case .starting:
            progress(recorder.isDictating ? "Preparing microphone…" : "Starting recording…")
        case .stopping:
            progress("Saving recording…")
        case .choosingSession:
            progress("Choose a recording session…")
        case .transcribing:
            HStack(spacing: 8) {
                progress(recorder.transcriptionStage ?? "Transcribing…")
                Spacer(minLength: 0)
                Button("Cancel", action: recorder.cancelTranscription)
            }
        }
    }

    private var sourceSwitcherPill: some View {
        Menu {
            Section("Capture Source") {
                Button {
                    recorder.source = .system
                } label: {
                    if recorder.source == .system {
                        Label("All output · Core Audio", systemImage: "checkmark")
                    } else {
                        Text("All output · Core Audio")
                    }
                }

                Button {
                    recorder.source = .screenKit
                } label: {
                    if recorder.source == .screenKit {
                        Label("ScreenCaptureKit", systemImage: "checkmark")
                    } else {
                        Text("ScreenCaptureKit")
                    }
                }
            }

            Section("Applications") {
                if recorder.apps.isEmpty {
                    Button("No audio apps detected") {}
                        .disabled(true)
                } else {
                    ForEach(recorder.apps) { app in
                        Button {
                            recorder.source = .application
                            recorder.selectedApp = app.id
                        } label: {
                            if recorder.source == .application && recorder.selectedApp == app.id {
                                Label(app.name, systemImage: "checkmark")
                            } else {
                                Text(app.name)
                            }
                        }
                    }
                }

                Button("Refresh Audio Apps", systemImage: "arrow.clockwise") {
                    recorder.refreshApps()
                }
            }

            Divider()

            Button("Setup Guide…", systemImage: "questionmark.circle") {
                openSetupGuide()
            }

            Button("Audio Settings…", systemImage: "gearshape") {
                showSettings()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: sourceIcon)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(activeSourceTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.6), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Select capture source or open settings")
    }

    private var activeSourceTitle: String {
        switch recorder.source {
        case .application:
            if let app = recorder.apps.first(where: { $0.id == recorder.selectedApp }) {
                return app.name
            }
            return "Select App"
        case .system:
            return "All output · Core Audio"
        case .screenKit:
            return "ScreenCaptureKit"
        }
    }

    private var sourceIcon: String {
        switch recorder.source {
        case .application:
            return "app.badge"
        case .system:
            return "speaker.wave.2"
        case .screenKit:
            return "display"
        }
    }

    private func showSettings() {
        NSApp.activate()
        openSettings()
    }

    private func openSetupGuide() {
        openWindow(id: "onboarding")
        NSApp.activate()
    }

    private func primaryButton(
        _ title: String,
        symbol: String,
        shortcut: String? = nil,
        tint: Color = .accentColor,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Label(title, systemImage: symbol)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 3.5))
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint)
        .controlSize(.large)
        .help(shortcut != nil ? "\(title) (\(shortcut!))" : title)
        .accessibilityLabel(shortcut != nil ? "\(title), \(shortcut!)" : title)
    }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var levels: some View {
        VStack(spacing: 6) {
            meter("System", symbol: "speaker.wave.2", reading: recorder.systemReading, diagnostic: systemDiagnostic)
            if recorder.includeMic {
                meter("Mic", symbol: "mic", reading: recorder.micReading, diagnostic: micDiagnostic)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private var systemDiagnostic: String {
        switch recorder.source {
        case .application:
            return "Waiting for application playback"
        case .system, .screenKit:
            return "Waiting for playback"
        }
    }

    private var micDiagnostic: String {
        "Muted mic"
    }

    private func meter(_ name: String, symbol: String, reading: TrackReading, diagnostic: String) -> some View {
        HStack(spacing: 8) {
            Label(name, systemImage: symbol)
                .font(.caption.weight(.medium))
                .frame(width: 54, alignment: .leading)
                .accessibilityHidden(true)

            GeometryReader { geometry in
                Capsule().fill(.secondary.opacity(0.16))
                    .accessibilityHidden(true)
                Capsule()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: .accentColor, location: 0),
                                .init(color: reading.level > 0.75 ? .orange : .accentColor, location: 0.8),
                                .init(color: reading.level > 0.9 ? .red : (reading.level > 0.75 ? .orange : .accentColor), location: 1.0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: geometry.size.width * reading.level)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: reading.level)
                    .accessibilityHidden(true)

                if reading.level > 0.05 {
                    Capsule()
                        .fill(reading.level > 0.85 ? Color.red : Color.primary.opacity(0.7))
                        .frame(width: 2, height: 7)
                        .offset(x: max(0, min(geometry.size.width - 2, geometry.size.width * reading.level - 1)), y: -1)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: reading.level)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 5)
            .accessibilityHidden(true)

            if reading.frames == 0 {
                Text(diagnostic)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reading.frames == 0 ? diagnostic : "\(name) audio active, level \(Int(reading.level * 100)) percent")
    }

    @ViewBuilder private var messages: some View {
        ForEach([recorder.problem, recorder.transcriptionProblem].compactMap { $0 }, id: \.self) { problem in
            Label(problem, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let settings = recorder.problemSettings {
            Button("Open \(settings.title) Settings…", action: settings.open)
                .controlSize(.small)
        }
        if recorder.phase == .ready, let status = recorder.status {
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct RecentTranscripts: View {
    @ObservedObject var library: TranscriptLibrary
    @Binding var selection: SavedTranscript.ID?
    @Binding var filter: TranscriptFilter
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedID: SavedTranscript.ID?

    private var recent: ArraySlice<SavedTranscript> {
        library.transcripts(matching: filter).prefix(3)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recent Transcripts")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                TranscriptFilterMenu(filter: $filter)
                Button("Open Library") { openTranscript() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            if recent.isEmpty, library.problem == nil {
                Text(filter.emptyTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(recent) { entry in
                HStack(spacing: 8) {
                    Button {
                        openTranscript(entry)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.preview.isEmpty ? entry.source : entry.preview)
                                .font(.subheadline)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            HStack(spacing: 6) {
                                Text(entry.source)
                                Text(entry.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityHint("Opens in Transcripts")

                    TranscriptStarButton(library: library, entry: entry)
                    Button {
                        copyTranscript(entry)
                    } label: {
                        Image(systemName: copiedID == entry.id ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(copiedID == entry.id ? .green : .primary)
                    }
                    .buttonStyle(.borderless)
                    .help(copiedID == entry.id ? "Copied" : "Copy transcript text")
                    .accessibilityLabel(copiedID == entry.id ? "Copied" : "Copy transcript text")
                }
                .padding(8)
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .onTapGesture {
                    openTranscript(entry)
                }
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 7))
            }
            if let message = library.problem ?? library.notice {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(library.problem == nil ? Color.secondary : .orange)
            }
        }
        .onAppear(perform: library.reload)
    }

    private func copyTranscript(_ entry: SavedTranscript) {
        library.copy(entry)
        withAnimation(.easeInOut(duration: 0.15)) {
            copiedID = entry.id
        }
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            if copiedID == entry.id {
                withAnimation(.easeInOut(duration: 0.15)) {
                    copiedID = nil
                }
            }
        }
    }

    private func openTranscript(_ entry: SavedTranscript? = nil) {
        if let entry {
            if (filter == .starred && !library.isStarred(entry)) ||
               (filter == .unstarred && library.isStarred(entry)) {
                filter = .all
            }
            selection = entry.id
        }
        openWindow(id: "transcripts")
        NSApp.activate()
    }
}
