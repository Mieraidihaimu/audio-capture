import AppKit
import EventKit
import Foundation
import os

private let log = Logger(subsystem: "AudioCapture", category: "RemindersExporter")

public enum RemindersExportError: LocalizedError, Sendable {
    case permissionDenied
    case noDefaultRemindersList
    case saveFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Reminders access was denied. Enable Audio Capture in System Settings → Privacy & Security → Reminders."
        case .noDefaultRemindersList:
            "No default Reminders list was found. Open the Reminders app once to configure a list."
        case .saveFailed(let detail):
            "Could not save reminder: \(detail)"
        }
    }
}

public enum RemindersExporter {
    public static func export(
        items: [BriefActionItem],
        sessionTitle: String,
        meetingDate: Date
    ) async throws -> Int {
        guard !items.isEmpty else { return 0 }

        let store = EKEventStore()
        let status = EKEventStore.authorizationStatus(for: .reminder)
        let granted: Bool
        switch status {
        case .fullAccess, .authorized:
            granted = true
        case .notDetermined:
            granted = try await store.requestFullAccessToReminders()
        case .denied, .restricted, .writeOnly:
            granted = false
        @unknown default:
            granted = false
        }

        guard granted else {
            throw RemindersExportError.permissionDenied
        }

        guard let calendar = store.defaultCalendarForNewReminders() else {
            throw RemindersExportError.noDefaultRemindersList
        }

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let dateStr = formatter.string(from: meetingDate)

        var saved = 0
        for item in items {
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = calendar
            reminder.title = item.task
            reminder.notes = "Owner: \(item.owner)\nSession: \(sessionTitle) (\(dateStr)) at [\(item.formattedTimestamp)]"
            do {
                try store.save(reminder, commit: false)
                saved += 1
            } catch {
                throw RemindersExportError.saveFailed(error.localizedDescription)
            }
        }

        do {
            try store.commit()
            log.info("Exported \(saved) action item(s) to Apple Reminders")
            return saved
        } catch {
            throw RemindersExportError.saveFailed(error.localizedDescription)
        }
    }

    @MainActor
    public static func openRemindersPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders") {
            NSWorkspace.shared.open(url)
        }
    }
}
