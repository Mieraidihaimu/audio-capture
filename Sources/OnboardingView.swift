import AppKit
import AVFoundation
import Combine
import CoreGraphics
import SwiftUI

@MainActor
final class OnboardingPermissionState: ObservableObject {
    @Published var systemAudioGranted: Bool = false
    @Published var microphoneGranted: Bool = false
    @Published var accessibilityGranted: Bool = false

    var allRequiredGranted: Bool {
        systemAudioGranted && microphoneGranted
    }

    init() {
        refresh()
    }

    func refresh() {
        // ScreenCaptureKit needs screen recording; the Core Audio sources need system audio only.
        systemAudioGranted = usesScreenCaptureKit
            ? CGPreflightScreenCaptureAccess()
            : SystemAudioPermission.current == .granted
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibilityGranted = AccessibilityPermission.isGranted
    }

    func openSystemAudioSettings() {
        if usesScreenCaptureKit {
            _ = CGRequestScreenCaptureAccess()
        } else if SystemAudioPermission.current == .notDetermined {
            Task {
                _ = await SystemAudioPermission.request()
                self.refresh()
            }
            return
        }
        PrivacyPane.systemAudio.open()
    }

    func openMicrophoneSettings() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                self.refresh()
            }
        } else {
            PrivacyPane.microphone.open()
        }
    }

    func openAccessibilitySettings() {
        AccessibilityPermission.request()
        PrivacyPane.accessibility.open()
    }

    private var usesScreenCaptureKit: Bool { Recorder.shared.source == .screenKit }
}

struct OnboardingView: View {
    @StateObject private var permissions = OnboardingPermissionState()
    @Environment(\.dismiss) private var dismiss

    var onDismiss: (() -> Void)?

    private let timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    init(onDismiss: (() -> Void)? = nil) {
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.top, 28)
                .padding(.horizontal, 24)
                .padding(.bottom, 20)

            Divider()

            checklist
                .padding(.horizontal, 24)
                .padding(.vertical, 18)

            Divider()

            footer
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
        }
        .frame(width: 520)
        .fixedSize(horizontal: true, vertical: false)
        .onAppear {
            permissions.refresh()
        }
        .onReceive(timer) { _ in
            permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.75)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 58, height: 58)
                    .shadow(color: Color.accentColor.opacity(0.3), radius: 8, x: 0, y: 4)

                Image(systemName: "waveform")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(spacing: 5) {
                Text("Welcome to Audio Capture")
                    .font(.title2.weight(.bold))

                Text("Configure essential permissions to record high-fidelity system audio, capture microphone input, and transcribe offline with push-to-talk dictation.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var checklist: some View {
        VStack(spacing: 14) {
            permissionRow(
                title: "System Audio Recording",
                explanation: "Required to record audio from running apps and system output. Note: Screen video is never recorded or captured.",
                symbol: "speaker.wave.3.fill",
                iconColor: .indigo,
                isGranted: permissions.systemAudioGranted,
                isOptional: false,
                action: permissions.openSystemAudioSettings
            )

            permissionRow(
                title: "Microphone Access",
                explanation: "Used for recording your voice alongside system audio and for push-to-talk dictation.",
                symbol: "mic.fill",
                iconColor: .blue,
                isGranted: permissions.microphoneGranted,
                isOptional: false,
                action: permissions.openMicrophoneSettings
            )

            permissionRow(
                title: "Accessibility (Optional)",
                explanation: "Allows Audio Capture to automatically paste transcribed dictation text directly into active apps.",
                symbol: "hand.raised.fill",
                iconColor: .purple,
                isGranted: permissions.accessibilityGranted,
                isOptional: true,
                action: permissions.openAccessibilitySettings
            )
        }
    }

    private func permissionRow(
        title: String,
        explanation: String,
        symbol: String,
        iconColor: Color,
        isGranted: Bool,
        isOptional: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(iconColor.opacity(0.15))
                    .frame(width: 38, height: 38)

                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(iconColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.body.weight(.semibold))

                    if isOptional {
                        Text("Optional")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(.quaternary.opacity(0.5), in: Capsule())
                    }
                }

                Text(explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 6) {
                statusBadge(isGranted: isGranted, isOptional: isOptional)

                Button(isGranted ? "Settings…" : "Allow…", action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func statusBadge(isGranted: Bool, isOptional: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.caption2)

            Text(isGranted ? "Granted" : "Needs Permission")
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .foregroundStyle(isGranted ? Color.green : (isOptional ? Color.secondary : Color.orange))
        .background(
            (isGranted ? Color.green : (isOptional ? Color.secondary : Color.orange)).opacity(0.12),
            in: Capsule()
        )
    }

    private var footer: some View {
        VStack(spacing: 12) {
            HStack {
                Button {
                    permissions.refresh()
                } label: {
                    Label("Refresh Status", systemImage: "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(action: completeOnboarding) {
                    Text(permissions.allRequiredGranted ? "Get Started" : "Continue")
                        .frame(minWidth: 100)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }

            Text("Permissions can be reviewed anytime in macOS System Settings → Privacy & Security, or via Help → Open Setup Guide…")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
    }

    private func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
        dismiss()
        onDismiss?()
    }
}
