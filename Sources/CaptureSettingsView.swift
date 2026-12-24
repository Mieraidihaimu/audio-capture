import AppKit
import SwiftUI

struct CaptureSettingsView: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var updater: UpdaterService
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section("Recording") {
                Picker("System audio", selection: $recorder.source) {
                    ForEach(CaptureSource.allCases) { source in
                        Text(source.rawValue).tag(source)
                    }
                }

                if recorder.source == .application {
                    appSelection
                }

                Text(sourceDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Include microphone", isOn: $recorder.includeMic)
                Toggle("Transcribe after recording", isOn: $recorder.autoTranscribe)

                Picker("Transcription model", selection: $recorder.whisperModel) {
                    ForEach(WhisperModelChoice.allCases) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                Picker("Spoken language", selection: $recorder.transcriptionLanguage) {
                    Text("Detect automatically").tag(TranscriptionLanguage?.none)
                    ForEach(TranscriptionLanguage.all) { language in
                        Text(language.name).tag(Optional(language))
                    }
                }
                .help("Choosing the language avoids wrong guesses on short or quiet audio.")
                if !recorder.whisperModel.isBundled {
                    Text("Larger models download once on first use and require an internet connection the first time.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(recorder.phase != .ready)

            Section("Meeting Intelligence") {
                Toggle("Auto-generate brief after transcription", isOn: $recorder.autoGenerateBrief)

                Picker("Default brief style", selection: $recorder.defaultBriefTemplate) {
                    ForEach(BriefTemplate.allCases) { template in
                        Text(template.rawValue).tag(template)
                    }
                }

                switch MeetingIntelligenceService.shared.modelAvailability() {
                case .available:
                    Label("Apple Intelligence ready (100% on-device).", systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .unavailable(let reason, _):
                    Label(reason, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Dictation") {
                Picker("Hold to dictate", selection: Binding(
                    get: { recorder.dictationKey },
                    set: { recorder.changeDictationKey($0) }
                )) {
                    ForEach(DictationKey.allCases, id: \.self) { key in
                        Text(key.name).tag(key)
                    }
                }
                .disabled(recorder.phase != .ready)

                Toggle("Auto-paste into active app", isOn: $recorder.autoPasteDictation)
                    .help("Automatically paste dictated text via ⌘V and restore your previous clipboard.")
                if let problem = recorder.shortcutProblem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    if recorder.activeDictationKey == nil {
                        Button("Retry Shortcut", action: recorder.installDictationShortcut)
                            .disabled(recorder.phase != .ready)
                        Button("Open Accessibility Settings") {
                            PrivacyPane.accessibility.open()
                        }
                    }
                }
            }

            Section {
                Button {
                    PrivacyPane.systemAudio.open()
                } label: {
                    HStack {
                        Label("Screen & System Audio", systemImage: "display")
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    PrivacyPane.microphone.open()
                } label: {
                    HStack {
                        Label("Microphone", systemImage: "mic")
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    PrivacyPane.accessibility.open()
                } label: {
                    HStack {
                        Label("Accessibility", systemImage: "hand.raised")
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    openWindow(id: "onboarding")
                    NSApp.activate()
                } label: {
                    HStack {
                        Label("Open Setup Guide…", systemImage: "questionmark.circle")
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                Text("System Permissions")
            } footer: {
                Text("Open macOS System Settings to manage permissions required for recording and dictation shortcuts.")
            }

            Section {
                Text("Available in Apple Shortcuts: Start Audio Recording, Stop Audio Recording, Toggle Dictation, Get Latest Transcript, and Summarize Latest Meeting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Shortcuts App") {
                    if let url = URL(string: "shortcuts://") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } header: {
                Text("Automation & Shortcuts")
            }

            Section("Updates") {
                Button("Check for Updates…", action: updater.checkForUpdates)
                    .disabled(!updater.canCheckForUpdates)
            }

            Section {
                Button("Transcribe a Session…", systemImage: "text.badge.plus", action: recorder.chooseSessionToTranscribe)
                    .disabled(recorder.phase != .ready)
                Button("Show Recordings in Finder", systemImage: "folder", action: recorder.showRecordings)
                Button("Show Last Session in Finder", systemImage: "clock", action: recorder.showLastSession)
                    .disabled(recorder.lastSession == nil)
            } header: {
                Text("Library")
            } footer: {
                Text("Transcription runs offline on this Mac.")
            }
            .buttonStyle(.link)

            Section {
                Button(recorder.phase == .recording ? "Stop & Quit" : "Quit Audio Capture", action: recorder.quit)
                    .disabled(recorder.phase != .ready && recorder.phase != .recording)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .frame(width: 460, height: 580)
        .onChange(of: recorder.source, initial: true) { _, source in
            if source == .application { recorder.refreshApps() }
        }
    }

    @ViewBuilder private var appSelection: some View {
        HStack(spacing: 8) {
            Picker("App", selection: $recorder.selectedApp) {
                Text(recorder.apps.isEmpty ? "No audio apps found" : "Choose an app").tag(String?.none)
                ForEach(recorder.apps) { app in
                    Text(app.name).tag(Optional(app.id))
                }
            }
            .disabled(recorder.apps.isEmpty)

            Button("Refresh audio apps", systemImage: "arrow.clockwise", action: recorder.refreshApps)
                .labelStyle(.iconOnly)
                .help("Refresh audio apps")
        }
        if let problem = recorder.appListProblem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private var sourceDescription: String {
        switch recorder.source {
        case .application:
            return "Play audio in the app, then refresh the list."
        case .system:
            return "Record playback from all apps using Core Audio."
        case .screenKit:
            return "Record playback using ScreenCaptureKit. Requires screen recording access."
        }
    }
}
