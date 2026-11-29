import AppKit
import SwiftUI

struct MeetingBriefView: View {
    let entry: SavedTranscript
    @ObservedObject var library: TranscriptLibrary
    @ObservedObject var playerModel: AudioPlayerModel
    let defaultTemplate: BriefTemplate

    @State private var selectedTemplate: BriefTemplate
    @State private var brief: MeetingBrief?
    @State private var partial: PartialMeetingBrief?
    @State private var currentHash: String = ""
    @State private var hasTranscriptContent: Bool = false
    @State private var hasScratchpadNotes: Bool = false
    @State private var availability: BriefModelAvailability = MeetingIntelligenceService.shared.modelAvailability()
    @State private var isGenerating = false
    @State private var stageText = ""
    @State private var errorMessage: String?
    @State private var remindersNotice: String?
    @State private var remindersPermissionDenied = false
    @State private var exportedItemIDs: Set<UUID> = []
    @State private var generationTask: Task<Void, Never>?

    init(
        entry: SavedTranscript,
        library: TranscriptLibrary,
        playerModel: AudioPlayerModel,
        defaultTemplate: BriefTemplate
    ) {
        self.entry = entry
        self.library = library
        self.playerModel = playerModel
        self.defaultTemplate = defaultTemplate
        _selectedTemplate = State(initialValue: defaultTemplate)
    }

    private var isStale: Bool {
        guard let brief, !currentHash.isEmpty else { return false }
        return brief.transcriptHash != currentHash
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if case .unavailable(let reason, let canOpenSettings) = availability {
                        availabilityBanner(reason: reason, canOpenSettings: canOpenSettings)
                    }

                    if let errorMessage {
                        errorBanner(errorMessage)
                    }

                    if let remindersNotice {
                        remindersBanner(remindersNotice)
                    }

                    if isStale && !isGenerating {
                        staleBanner
                    }

                    if isGenerating {
                        streamingView
                    } else if let brief {
                        completedBriefView(brief)
                    } else {
                        emptyStateView
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: entry.id) {
            refreshState()
        }
        .onChange(of: library.briefRevision) { _, _ in
            refreshState()
        }
        .onDisappear {
            generationTask?.cancel()
            generationTask = nil
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Picker("Brief Style", selection: $selectedTemplate) {
                ForEach(BriefTemplate.allCases) { template in
                    Label(template.rawValue, systemImage: template.systemImage).tag(template)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 210)
            .disabled(isGenerating)

            Spacer()

            if isGenerating {
                Button("Cancel", role: .cancel) {
                    generationTask?.cancel()
                    generationTask = nil
                    isGenerating = false
                    partial = nil
                    stageText = ""
                }
                .controlSize(.small)
            } else {
                if let brief {
                    Button {
                        library.copyBriefMarkdown(brief, entry: entry)
                    } label: {
                        Label("Copy Markdown", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)

                    if !brief.actionItems.isEmpty {
                        Button {
                            sendToReminders(brief.actionItems)
                        } label: {
                            Label("Send All to Reminders", systemImage: "checklist")
                        }
                        .controlSize(.small)
                    }
                }

                Button {
                    generateBrief()
                } label: {
                    Label(brief == nil ? "Generate Brief" : "Regenerate", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!availability.isAvailable || !hasTranscriptContent)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private func availabilityBanner(reason: String, canOpenSettings: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "apple.intelligence")
                .font(.title3)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Intelligence Unavailable")
                    .font(.subheadline.weight(.semibold))
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if canOpenSettings {
                Button("Open Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.Siri-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            Button("Dismiss") { errorMessage = nil }
                .buttonStyle(.borderless)
                .font(.caption)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func remindersBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: remindersPermissionDenied ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(remindersPermissionDenied ? .orange : .green)
            Text(message)
                .font(.caption)
            Spacer()
            if remindersPermissionDenied {
                Button("Open Privacy Settings") {
                    RemindersExporter.openRemindersPrivacySettings()
                }
                .controlSize(.small)
            }
            Button("Dismiss") {
                remindersNotice = nil
                remindersPermissionDenied = false
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(10)
        .background(
            (remindersPermissionDenied ? Color.orange : Color.green).opacity(0.1),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    private var staleBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.orange)
            Text("Transcript or scratchpad notes were updated since this brief was generated.")
                .font(.caption)
            Spacer()
            Button("Regenerate Brief") {
                generateBrief()
            }
            .controlSize(.small)
            .disabled(!availability.isAvailable)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("On-Device Meeting Intelligence")
                        .font(.headline)
                    Text(selectedTemplate.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if hasScratchpadNotes {
                Label("Live Scratchpad notes and bookmarks will be fused into this brief.", systemImage: "note.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !hasTranscriptContent {
                Text("This session does not have transcript text yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    generateBrief()
                } label: {
                    Label("Generate \(selectedTemplate.rawValue)", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!availability.isAvailable)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var streamingView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(stageText.isEmpty ? "Synthesizing brief on-device…" : stageText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            if let partial {
                if let summary = partial.summary, !summary.isEmpty {
                    briefSectionCard(title: "Executive Summary", icon: "text.alignleft") {
                        Text(summary)
                            .font(.body)
                            .lineSpacing(4)
                    }
                }
                if !partial.scratchpadHighlights.isEmpty {
                    bulletListCard(title: "Scratchpad Highlights", icon: "note.text", items: partial.scratchpadHighlights)
                }
                if !partial.decisions.isEmpty {
                    decisionsCard(partial.decisions)
                }
                if !partial.actionItems.isEmpty {
                    actionItemsCard(partial.actionItems, interactiveReminders: false)
                }
                if !partial.openQuestions.isEmpty {
                    bulletListCard(title: "Open Questions", icon: "questionmark.circle", items: partial.openQuestions)
                }
            }
        }
    }

    private func completedBriefView(_ brief: MeetingBrief) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            briefSectionCard(title: "Executive Summary", icon: "text.alignleft") {
                Text(brief.summary)
                    .font(.body)
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }

            if !brief.scratchpadHighlights.isEmpty {
                bulletListCard(title: "Scratchpad Highlights", icon: "note.text", items: brief.scratchpadHighlights)
            }

            if !brief.decisions.isEmpty {
                decisionsCard(brief.decisions)
            }

            if !brief.actionItems.isEmpty {
                actionItemsCard(brief.actionItems, interactiveReminders: true)
            }

            if !brief.openQuestions.isEmpty {
                bulletListCard(title: "Open Questions", icon: "questionmark.circle", items: brief.openQuestions)
            }

            if !brief.warnings.isEmpty {
                briefSectionCard(title: "Synthesis Notes", icon: "info.circle") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(brief.warnings, id: \.self) { warning in
                            Text("• \(warning)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Label("100% On-Device · Apple Intelligence", systemImage: "lock.shield")
                Text("·")
                Text(brief.template.rawValue)
                Text("·")
                Text(brief.generatedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.top, 4)
        }
    }

    private func briefSectionCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.headline)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func bulletListCard(title: String, icon: String, items: [String]) -> some View {
        briefSectionCard(title: title, icon: icon) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        Text(item)
                            .font(.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func decisionsCard(_ decisions: [BriefDecision]) -> some View {
        briefSectionCard(title: "Key Decisions", icon: "checkmark.seal") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(decisions) { decision in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .top, spacing: 8) {
                            if let stamp = decision.formattedTimestamp, let seconds = decision.timestampSeconds {
                                timestampChip(label: stamp, seconds: seconds)
                            }
                            Text(decision.text)
                                .font(.body.weight(.medium))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let rationale = decision.rationale, !rationale.isEmpty {
                            Text(rationale)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func actionItemsCard(_ items: [BriefActionItem], interactiveReminders: Bool) -> some View {
        briefSectionCard(title: "Action Items", icon: "checklist") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        timestampChip(label: item.formattedTimestamp, seconds: item.timestampSeconds)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.task)
                                .font(.body)
                                .textSelection(.enabled)
                            Text("Owner: \(item.owner)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if interactiveReminders {
                            let exported = exportedItemIDs.contains(item.id)
                            Button {
                                sendToReminders([item])
                            } label: {
                                Label(exported ? "Added" : "Remind", systemImage: exported ? "checkmark.circle.fill" : "bell.badge")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(exported)
                            .help("Add this action item to Apple Reminders")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func timestampChip(label: String, seconds: Double) -> some View {
        Button {
            playerModel.seekAndPlay(to: seconds)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "play.fill")
                    .font(.system(size: 7, weight: .bold))
                Text(label)
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .disabled(playerModel.availableTracks.isEmpty)
        .help(playerModel.availableTracks.isEmpty ? "No audio recording available" : "Play audio from \(label)")
    }

    private func refreshState() {
        availability = MeetingIntelligenceService.shared.modelAvailability()
        let inputs = library.briefInputs(for: entry.session, fallbackEntry: entry)
        currentHash = inputs.hash
        hasTranscriptContent = !inputs.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        hasScratchpadNotes = !(inputs.scratchpadContext ?? "").isEmpty

        if let loaded = library.brief(for: entry.session) {
            brief = loaded
            selectedTemplate = loaded.template
        } else {
            brief = nil
            selectedTemplate = defaultTemplate
        }
        errorMessage = nil
        remindersNotice = nil
        remindersPermissionDenied = false
        exportedItemIDs.removeAll()
    }

    private func generateBrief() {
        generationTask?.cancel()
        errorMessage = nil
        remindersNotice = nil
        isGenerating = true
        partial = PartialMeetingBrief()
        stageText = "Preparing on-device model…"

        let session = entry.session
        let template = selectedTemplate
        let inputs = library.briefInputs(for: session, fallbackEntry: entry)

        generationTask = Task(priority: .userInitiated) {
            do {
                let generated = try await MeetingIntelligenceService.shared.generateBrief(
                    session: session,
                    transcript: inputs.transcript,
                    scratchpadContext: inputs.scratchpadContext,
                    template: template,
                    allowShortTranscript: true
                ) { update in
                    await MainActor.run {
                        self.stageText = update.stage
                        if let partialUpdate = update.partial {
                            self.partial = partialUpdate
                        }
                    }
                }

                try Task.checkCancellation()
                try await MainActor.run {
                    try library.saveBrief(generated, for: session)
                    self.brief = generated
                    self.currentHash = generated.transcriptHash
                    self.partial = nil
                    self.isGenerating = false
                    self.stageText = ""
                    self.exportedItemIDs.removeAll()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.isGenerating = false
                    self.partial = nil
                    self.stageText = ""
                }
            } catch {
                await MainActor.run {
                    self.isGenerating = false
                    self.partial = nil
                    self.stageText = ""
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func sendToReminders(_ items: [BriefActionItem]) {
        remindersNotice = nil
        remindersPermissionDenied = false
        let sessionTitle = entry.source
        let meetingDate = entry.date

        Task {
            do {
                let count = try await RemindersExporter.export(
                    items: items,
                    sessionTitle: sessionTitle,
                    meetingDate: meetingDate
                )
                await MainActor.run {
                    for item in items {
                        exportedItemIDs.insert(item.id)
                    }
                    remindersNotice = count == 1
                        ? "Added 1 action item to Apple Reminders."
                        : "Added \(count) action items to Apple Reminders."
                }
            } catch RemindersExportError.permissionDenied {
                await MainActor.run {
                    remindersPermissionDenied = true
                    remindersNotice = RemindersExportError.permissionDenied.errorDescription
                }
            } catch {
                await MainActor.run {
                    remindersNotice = error.localizedDescription
                }
            }
        }
    }
}

struct SessionScratchpadTabView: View {
    let session: URL
    @ObservedObject var library: TranscriptLibrary
    @ObservedObject var playerModel: AudioPlayerModel

    private var document: ScratchpadDocument? {
        library.scratchpadDocument(for: session)
    }

    private var plainNotes: String? {
        library.notes(for: session)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let document, !document.entries.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Timestamped Scratchpad Entries", systemImage: "note.text")
                            .font(.headline)

                        ForEach(document.entries) { entry in
                            HStack(alignment: .top, spacing: 10) {
                                Button {
                                    playerModel.seekAndPlay(to: entry.timestamp)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 7, weight: .bold))
                                        Text(entry.formattedTimestamp)
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                                }
                                .buttonStyle(.plain)
                                .disabled(playerModel.availableTracks.isEmpty)

                                Text(entry.text)
                                    .font(.body)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(10)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }

                if let raw = document?.rawNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Raw Scratchpad Notes", systemImage: "square.and.pencil")
                            .font(.headline)
                        Text(raw)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                if let plainNotes, !plainNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Session Notes", systemImage: "doc.plaintext")
                            .font(.headline)
                        Text(plainNotes)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                if (document?.entries.isEmpty ?? true)
                    && (document?.rawNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    && (plainNotes?.isEmpty ?? true) {
                    ContentUnavailableView(
                        "No Scratchpad Notes",
                        systemImage: "note.text",
                        description: Text("Use the Live Scratchpad during a recording to capture timestamped notes.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 260)
                }
            }
            .padding(24)
        }
    }
}
