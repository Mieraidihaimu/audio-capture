import AppKit
import os
import SwiftUI

private let log = Logger(subsystem: "AudioCapture", category: "Scratchpad")

// MARK: - Data Models

public struct ScratchpadEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: TimeInterval
    public let formattedTimestamp: String
    public var text: String
    public let createdAt: Date

    public init(id: UUID = UUID(), timestamp: TimeInterval, text: String, createdAt: Date = Date()) {
        self.id = id
        self.timestamp = timestamp
        self.text = text
        self.createdAt = createdAt
        let total = Int(max(0, timestamp))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            self.formattedTimestamp = String(format: "%02d:%02d:%02d", hours, minutes, seconds)
        } else {
            self.formattedTimestamp = String(format: "%02d:%02d", minutes, seconds)
        }
    }
}

public struct ScratchpadDocument: Codable, Sendable {
    public var version: Int = 1
    public var sessionDate: Date
    public var entries: [ScratchpadEntry]
    public var rawNotes: String?

    public init(sessionDate: Date = Date(), entries: [ScratchpadEntry], rawNotes: String? = nil) {
        self.version = 1
        self.sessionDate = sessionDate
        self.entries = entries
        self.rawNotes = rawNotes
    }
}

// MARK: - Scratchpad Model

@MainActor
public final class ScratchpadModel: ObservableObject {
    public static let shared = ScratchpadModel()

    @Published public var entries: [ScratchpadEntry] = []
    @Published public var rawNotes: String = ""
    @Published public var inputText: String = ""
    @Published public var isRecording: Bool = false
    @Published public var elapsedSeconds: TimeInterval = 0
    @Published public var lastSavedNotice: String?
    @Published public var isPinned: Bool = true {
        didSet {
            ScratchpadWindowController.shared.setAlwaysOnTop(isPinned)
        }
    }

    private var activeSessionFolder: URL?
    private var autosaveTask: Task<Void, Never>?

    public init() {}

    public var formattedElapsedTime: String {
        let total = Int(max(0, elapsedSeconds))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public func startSession(folder: URL) {
        log.info("Starting scratchpad session for: \(folder.lastPathComponent, privacy: .public)")
        activeSessionFolder = folder
        isRecording = true
        elapsedSeconds = 0

        // If user already took notes before clicking record, save them now
        if !entries.isEmpty || !rawNotes.isEmpty {
            saveToDisk()
        }
    }

    public func updateElapsed(_ seconds: TimeInterval) {
        elapsedSeconds = seconds
    }

    public func finishSession() {
        log.info("Finishing scratchpad session")
        isRecording = false
        saveToDisk()
        activeSessionFolder = nil
    }

    public func addEntry(text: String, timestamp: TimeInterval? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let time = timestamp ?? elapsedSeconds
        let entry = ScratchpadEntry(timestamp: time, text: trimmed)
        entries.append(entry)

        // Keep raw notes in sync
        let bulletLine = "[\(entry.formattedTimestamp)] \(entry.text)"
        if rawNotes.isEmpty {
            rawNotes = bulletLine
        } else {
            rawNotes += "\n" + bulletLine
        }

        inputText = ""
        scheduleAutosave()

        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        postVoiceOverAnnouncement("Note added: \(trimmed)")
    }

    public func removeEntry(id: UUID) {
        entries.removeAll { $0.id == id }
        syncRawNotesFromEntries()
        scheduleAutosave()
    }

    public func updateEntry(id: UUID, newText: String) {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].text = newText
            syncRawNotesFromEntries()
            scheduleAutosave()
        }
    }

    public func updateRawNotes(_ newText: String) {
        rawNotes = newText
        scheduleAutosave()
    }

    public func clearAll() {
        entries.removeAll()
        rawNotes = ""
        inputText = ""
        lastSavedNotice = nil
        if let folder = activeSessionFolder {
            let notesURL = folder.appendingPathComponent("notes.txt")
            let jsonURL = folder.appendingPathComponent("scratchpad.json")
            try? FileManager.default.removeItem(at: notesURL)
            try? FileManager.default.removeItem(at: jsonURL)
        }
    }

    public func plainTextNotes() -> String {
        if !entries.isEmpty {
            return entries.map { "[\($0.formattedTimestamp)] \($0.text)" }.joined(separator: "\n")
        } else {
            return rawNotes
        }
    }

    public func copyToClipboard() {
        let text = plainTextNotes()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastSavedNotice = "Copied to clipboard"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.lastSavedNotice == "Copied to clipboard" {
                self?.lastSavedNotice = nil
            }
        }
    }

    private func syncRawNotesFromEntries() {
        rawNotes = entries.map { "[\($0.formattedTimestamp)] \($0.text)" }.joined(separator: "\n")
    }

    public func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.saveToDisk()
        }
    }

    public func saveToDisk(folder: URL? = nil) {
        guard let targetFolder = folder ?? activeSessionFolder else { return }
        do {
            try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)

            // 1. Save notes.txt
            let text = plainTextNotes()
            let notesURL = targetFolder.appendingPathComponent("notes.txt")
            try text.write(to: notesURL, atomically: true, encoding: .utf8)

            // 2. Save scratchpad.json
            let doc = ScratchpadDocument(sessionDate: Date(), entries: entries, rawNotes: rawNotes)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let jsonData = try encoder.encode(doc)
            let jsonURL = targetFolder.appendingPathComponent("scratchpad.json")
            try jsonData.write(to: jsonURL, options: .atomic)

            log.info("Scratchpad saved successfully to \(targetFolder.lastPathComponent, privacy: .public)")
            lastSavedNotice = "Saved to session"
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                if self?.lastSavedNotice == "Saved to session" {
                    self?.lastSavedNotice = nil
                }
            }
        } catch {
            log.error("Failed to save scratchpad: \(error.localizedDescription)")
            lastSavedNotice = "Save failed: \(error.localizedDescription)"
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

// MARK: - Window Controller

@MainActor
public final class ScratchpadWindowController: NSObject, ObservableObject, NSWindowDelegate {
    public static let shared = ScratchpadWindowController()

    @Published public private(set) var isVisible: Bool = false
    private var window: NSPanel?

    private override init() {
        super.init()
    }

    public func show() {
        ensureWindow()
        window?.orderFrontRegardless()
        window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        isVisible = true
    }

    public func hide() {
        window?.orderOut(nil)
        isVisible = false
    }

    public func toggle() {
        if isVisible && window?.isVisible == true {
            hide()
        } else {
            show()
        }
    }

    public func setAlwaysOnTop(_ onTop: Bool) {
        window?.level = onTop ? .floating : .normal
    }

    private func ensureWindow() {
        if window == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 100, y: 100, width: 380, height: 480),
                styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            panel.title = "Meeting Scratchpad"
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.level = ScratchpadModel.shared.isPinned ? .floating : .normal
            panel.minSize = NSSize(width: 320, height: 340)
            panel.setFrameAutosaveName("AudioCapture.ScratchpadWindow")
            panel.contentView = NSHostingView(rootView: ScratchpadView())
            panel.delegate = self
            self.window = panel
        }
    }

    public func windowWillClose(_ notification: Notification) {
        isVisible = false
    }
}

// MARK: - SwiftUI View

public struct ScratchpadView: View {
    @ObservedObject var model = ScratchpadModel.shared
    @ObservedObject var recorder = Recorder.shared
    @State private var selectedTab: ScratchpadTab = .bullets
    @FocusState private var isInputFocused: Bool
    @State private var showingClearConfirmation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum ScratchpadTab: String, CaseIterable {
        case bullets = "Bullets"
        case raw = "Raw Text"
    }

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            switch selectedTab {
            case .bullets:
                bulletsView
            case .raw:
                rawTextView
            }

            Divider()
            footer
        }
        .frame(minWidth: 320, minHeight: 340)
        .background(.background)
        .alert("Clear all notes?", isPresented: $showingClearConfirmation) {
            Button("Clear Notes", role: .destructive) {
                model.clearAll()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will delete all notes taken during this session.")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "note.text")
                        .foregroundStyle(Color.accentColor)
                    Text("Meeting Scratchpad")
                        .font(.headline)
                }

                HStack(spacing: 6) {
                    if model.isRecording {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 7, height: 7)
                            .symbolEffect(.pulse, isActive: !reduceMotion)
                        Text("Recording · \(model.formattedElapsedTime)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.red)
                    } else {
                        Circle()
                            .fill(Color.secondary.opacity(0.6))
                            .frame(width: 7, height: 7)
                        Text("Session Idle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            Picker("Mode", selection: $selectedTab) {
                ForEach(ScratchpadTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()

            Button {
                model.isPinned.toggle()
            } label: {
                Image(systemName: model.isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(model.isPinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(model.isPinned ? "Always on top (active)" : "Always on top (disabled)")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    // MARK: - Bullets View

    private var bulletsView: some View {
        VStack(spacing: 0) {
            if model.entries.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "list.bullet.clipboard")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary.opacity(0.5))
                    Text("No notes yet")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("Type a quick bullet point below and press Return.\nEach note gets tagged with the session timestamp.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(model.entries) { entry in
                                ScratchpadEntryRow(entry: entry) {
                                    model.removeEntry(id: entry.id)
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: model.entries.count) { _, _ in
                        if let last = model.entries.last {
                            withAnimation {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                    }
                }
            }

            Divider()

            // Quick entry text field
            HStack(spacing: 8) {
                TextField("Add bullet point… (press Return)", text: $model.inputText)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($isInputFocused)
                    .onSubmit {
                        submitCurrentEntry()
                    }

                Button {
                    submitCurrentEntry()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(model.inputText.trimmingCharacters(in: .whitespaces).isEmpty ? Color.secondary.opacity(0.3) : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(model.inputText.trimmingCharacters(in: .whitespaces).isEmpty)
                .help("Add note (Return)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        }
    }

    private func submitCurrentEntry() {
        guard !model.inputText.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.addEntry(text: model.inputText)
        isInputFocused = true
    }

    // MARK: - Raw Text View

    private var rawTextView: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    let timestamp = "[\(model.formattedElapsedTime)] "
                    model.rawNotes += (model.rawNotes.isEmpty ? "" : "\n") + timestamp
                    model.scheduleAutosave()
                } label: {
                    Label("Insert Timestamp (\(model.formattedElapsedTime))", systemImage: "clock")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))

            Divider()

            TextEditor(text: Binding(
                get: { model.rawNotes },
                set: { model.updateRawNotes($0) }
            ))
            .font(.system(.body, design: .monospaced))
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if let notice = model.lastSavedNotice {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption2)
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if model.isRecording {
                Text("Autosaving to session")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("Ready")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            // Bookmark hotkey button
            Button {
                if model.isRecording {
                    _ = recorder.addBookmark()
                } else {
                    model.addEntry(text: "Bookmark")
                }
            } label: {
                Label("Bookmark", systemImage: "bookmark")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Bookmark Moment (⌘⇧M)")

            Button {
                model.copyToClipboard()
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(model.entries.isEmpty && model.rawNotes.isEmpty)
            .help("Copy notes to clipboard")

            Button {
                showingClearConfirmation = true
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .controlSize(.small)
            .disabled(model.entries.isEmpty && model.rawNotes.isEmpty)
            .help("Clear notes")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Entry Row

private struct ScratchpadEntryRow: View {
    let entry: ScratchpadEntry
    let onDelete: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(entry.formattedTimestamp)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
                .foregroundStyle(Color.accentColor)

            Text(entry.text)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

            if isHovering {
                Button(action: onDelete) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Delete note")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovering ? Color.secondary.opacity(0.08) : Color.clear)
        )
        .onHover { isHovering = $0 }
    }
}
