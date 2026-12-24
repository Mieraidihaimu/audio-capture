import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

private let log = Logger(subsystem: "AudioCapture", category: "Permissions")

enum PrivacyPane: String {
    case microphone = "Privacy_Microphone"
    case systemAudio = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"

    var title: String {
        switch self {
        case .microphone: "Microphone"
        case .systemAudio: "Screen & System Audio Recording"
        case .accessibility: "Accessibility"
        }
    }

    @MainActor
    func open() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Core Audio process taps have their own permission, separate from screen recording. A denied tap
/// still starts but delivers only silence, and macOS has no public API to read the permission.
/// The TCC functions are looked up at runtime; if they are missing the status is `.unknown`.
enum SystemAudioPermission: Equatable {
    case granted, denied, notDetermined, unknown

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture"

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let library = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW),
              let symbol = dlsym(library, name) else {
            log.error("\(name, privacy: .public) is unavailable")
            return nil
        }
        return unsafeBitCast(symbol, to: type)
    }

    init(preflightResult: Int?) {
        self = switch preflightResult {
        case 0: .granted
        case 1: .denied
        case 2: .notDetermined
        default: .unknown
        }
    }

    static var current: Self {
        let preflight = function("TCCAccessPreflight", as: Preflight.self)
        return Self(preflightResult: preflight?(service as CFString, nil))
    }

    static func request() async -> Self {
        guard let request = function("TCCAccessRequest", as: Request.self) else { return .unknown }
        return await withCheckedContinuation { continuation in
            request(service as CFString, nil) { granted in
                continuation.resume(returning: granted ? .granted : .denied)
            }
        }
    }

    static func authorize() async throws {
        var status = current
        if status == .notDetermined { status = await request() }
        // Screen recording access can also cover system audio, so only stop when both are missing.
        guard status == .denied, !CGPreflightScreenCaptureAccess() else { return }
        throw CaptureError(
            "Allow Audio Capture under System Settings → Privacy & Security → Screen & System Audio Recording. If it is already on, turn it off and on again, then reopen the app.",
            settings: .systemAudio
        )
    }
}

enum AccessibilityPermission {
    static var isGranted: Bool { AXIsProcessTrusted() }

    /// Shows the macOS prompt, which also adds the app to the Accessibility list.
    @discardableResult
    static func request() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}
