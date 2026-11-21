import AppKit
import SwiftUI

@MainActor
private final class DictationOverlayState: ObservableObject {
    enum Mode: Equatable {
        case recording
        case transcribing
    }

    @Published var mode: Mode = .recording
    @Published var level = 0.0
    @Published var isStarting = true
    @Published var shortcut: DictationKey?
    @Published var stage = "Transcribing…"
}

@MainActor
final class DictationOverlayController {
    private let state = DictationOverlayState()
    private var panel: NSPanel?

    func show(shortcut: DictationKey?) {
        state.mode = .recording
        state.level = 0
        state.isStarting = true
        state.shortcut = shortcut
        state.stage = "Transcribing…"

        ensurePanel()
        panel?.orderFrontRegardless()
        panel?.invalidateShadow()
    }

    func showTranscribing(stage: String = "Transcribing…") {
        ensurePanel()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let anim: Animation = reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.75)
        withAnimation(anim) {
            state.mode = .transcribing
            state.stage = stage
        }
        panel?.orderFrontRegardless()
        panel?.invalidateShadow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.panel?.invalidateShadow()
        }
    }

    func updateStage(_ stage: String) {
        if state.mode == .transcribing {
            state.stage = stage
        }
    }

    func update(level: Double, isStarting: Bool) {
        state.level = level
        state.isStarting = isStarting
    }

    func hide() {
        panel?.orderOut(nil)
        state.mode = .recording
    }

    private func ensurePanel() {
        if panel == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 300, height: 110),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            panel.contentView = NSHostingView(rootView: DictationOverlayView(state: state))
            self.panel = panel
        }

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            panel?.setFrameOrigin(NSPoint(x: screen.frame.midX - 150, y: screen.frame.midY - 55))
        }
    }
}

private struct DictationOverlayView: View {
    @ObservedObject var state: DictationOverlayState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if state.mode == .transcribing {
                transcribingCard
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92)))
            } else {
                recordingCard
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .frame(
            width: state.mode == .transcribing ? 210 : 300,
            height: state.mode == .transcribing ? 46 : 110
        )
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 23))
        .overlay(RoundedRectangle(cornerRadius: 23).stroke(.white.opacity(0.12), lineWidth: 1))
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.75), value: state.mode)
        .frame(width: 300, height: 110)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
    }

    private var transcribingCard: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .tint(.cyan)

            Text(state.stage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
    }

    private var recordingCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.cyan)
                    .frame(width: 38, height: 38)
                    .background(.cyan.opacity(0.13), in: Circle())

                if state.isStarting {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                        HStack(spacing: 4) {
                            ForEach(0..<25) { index in
                                Capsule()
                                    .fill(.cyan.opacity(0.55 + Double(index % 3) * 0.2))
                                    .frame(width: 4, height: barHeight(index, time: context.date.timeIntervalSinceReferenceDate))
                            }
                        }
                        .frame(height: 40)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            Text(state.isStarting ? "Preparing microphone…" : finishHint)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 22)
    }

    private var finishHint: String {
        if let shortcut = state.shortcut { return "Release \(shortcut.symbols) to transcribe · Esc to cancel" }
        return "Finish dictation from the menu · Esc to cancel"
    }

    private var accessibilityLabel: String {
        switch state.mode {
        case .transcribing: "Transcribing audio"
        case .recording where state.isStarting: "Preparing microphone"
        case .recording: "Dictating"
        }
    }

    private var accessibilityValue: String {
        switch state.mode {
        case .transcribing: state.stage
        case .recording: "\(Int(state.level * 100)) percent audio level"
        }
    }

    private func barHeight(_ index: Int, time: TimeInterval) -> Double {
        let center = 1 - abs(Double(index) - 12) / 14
        let motion = reduceMotion ? 0.75 : (0.45 + 0.55 * abs(sin(time * 7 + Double(index) * 0.55)))
        return 4 + 35 * center * motion * max(0.04, min(1, state.level))
    }
}
