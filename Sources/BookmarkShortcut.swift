import AppKit
import Carbon
import os
import SwiftUI

private let log = Logger(subsystem: "AudioCapture", category: "BookmarkShortcut")

public struct SessionBookmark: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: TimeInterval
    public let formattedTimestamp: String
    public let date: Date
    public var label: String?

    public init(id: UUID = UUID(), timestamp: TimeInterval, date: Date = Date(), label: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.date = date
        self.label = label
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

@MainActor
final class BookmarkShortcut {
    static let symbols = "⌘⇧M"
    static let name = "Command–Shift–M"

    private let identifier = EventHotKeyID(signature: 0x41436170, id: 0x424B4D) // 'ACap', 'BKM'
    private let onBookmark: @MainActor () -> Void
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    init(onBookmark: @escaping @MainActor () -> Void) throws {
        log.info("Registering bookmark shortcut: \(Self.name)")
        self.onBookmark = onBookmark
        let target = GetEventDispatcherTarget()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            target,
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    let shortcut = Unmanaged<BookmarkShortcut>.fromOpaque(context).takeUnretainedValue()
                    return shortcut.handle(event)
                }
            },
            1, &eventType,
            Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard handlerStatus == noErr else {
            log.error("Failed to install event handler for BookmarkShortcut: macOS \(handlerStatus)")
            throw CaptureError("Could not set up bookmark shortcut (macOS \(handlerStatus)).")
        }

        let modifiers = UInt32(cmdKey | shiftKey)
        let keyStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_M), modifiers, identifier, target,
            OptionBits(kEventHotKeyExclusive), &hotKey
        )
        guard keyStatus == noErr else {
            if let handler { RemoveEventHandler(handler) }
            handler = nil
            if keyStatus == eventHotKeyExistsErr {
                log.error("Bookmark shortcut \(Self.symbols) is already in use")
                throw CaptureError("\(Self.symbols) is already in use.")
            }
            log.error("Failed to register hot key \(Self.symbols): macOS \(keyStatus)")
            throw CaptureError("\(Self.symbols) could not be registered (macOS \(keyStatus)).")
        }
        log.info("BookmarkShortcut (\(Self.symbols)) registered successfully")
    }

    private func handle(_ event: EventRef) -> OSStatus {
        var eventIdentifier = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &eventIdentifier
        )
        guard status == noErr,
              eventIdentifier.signature == identifier.signature,
              eventIdentifier.id == identifier.id else {
            return OSStatus(eventNotHandledErr)
        }

        onBookmark()
        return noErr
    }

    isolated deinit {
        log.info("Unregistering bookmark shortcut")
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - Floating Bookmark HUD Toast

@MainActor
final class BookmarkHUDController {
    static let shared = BookmarkHUDController()

    private let state = BookmarkHUDState()
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    func show(timestamp: String, label: String? = nil) {
        state.timestamp = timestamp
        state.label = label
        state.visible = true

        ensurePanel()

        // Haptic feedback
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)

        panel?.orderFrontRegardless()
        panel?.invalidateShadow()

        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self.state.visible = false
            }
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled, !self.state.visible else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func ensurePanel() {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 280, height: 60),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.ignoresMouseEvents = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: BookmarkHUDView(state: state))
            self.panel = p
        }

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            // Position near the top-center of the screen
            let originX = screen.frame.midX - 140
            let originY = screen.frame.maxY - 120
            panel?.setFrameOrigin(NSPoint(x: originX, y: originY))
        }
    }
}

@MainActor
private final class BookmarkHUDState: ObservableObject {
    @Published var timestamp = "00:00"
    @Published var label: String?
    @Published var visible = false
}

private struct BookmarkHUDView: View {
    @ObservedObject var state: BookmarkHUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.orange.opacity(0.18))
                    .frame(width: 32, height: 32)
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.orange)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(state.label ?? "Moment Bookmarked")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("Bookmarked at \(state.timestamp)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(width: 270, height: 56)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .opacity(state.visible ? 1 : 0)
        .scaleEffect(state.visible ? 1.0 : (reduceMotion ? 1.0 : 0.92))
        .animation(
            reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.32, dampingFraction: 0.78),
            value: state.visible
        )
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Moment bookmarked at \(state.timestamp)")
    }
}
