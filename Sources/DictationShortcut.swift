import AppKit
import Carbon
import os

private let log = Logger(subsystem: "AudioCapture", category: "DictationShortcut")

enum DictationKey: String, CaseIterable {
    case optionSpace
    case controlShiftSpace

    var name: String {
        switch self {
        case .optionSpace: "Option–Space"
        case .controlShiftSpace: "Control–Shift–Space"
        }
    }

    var symbols: String {
        switch self {
        case .optionSpace: "⌥ Space"
        case .controlShiftSpace: "⌃⇧ Space"
        }
    }

    fileprivate var modifiers: UInt32 {
        switch self {
        case .optionSpace: UInt32(optionKey)
        case .controlShiftSpace: UInt32(controlKey | shiftKey)
        }
    }
}

@MainActor
final class DictationShortcut {
    let key: DictationKey
    private var identifier: EventHotKeyID { EventHotKeyID(signature: 0x41436170, id: key.modifiers) }
    private let onPress: @MainActor () -> Void
    private let onRelease: @MainActor () -> Void
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var isPressed = false

    init(
        key: DictationKey,
        onPress: @escaping @MainActor () -> Void,
        onRelease: @escaping @MainActor () -> Void
    ) throws {
        log.info("Registering dictation shortcut: \(key.name)")
        self.key = key
        self.onPress = onPress
        self.onRelease = onRelease
        let target = GetEventDispatcherTarget()
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let handlerStatus = InstallEventHandler(
            target,
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                // The AppKit event loop calls the dispatcher on the main thread.
                return MainActor.assumeIsolated {
                    let shortcut = Unmanaged<DictationShortcut>.fromOpaque(context).takeUnretainedValue()
                    return shortcut.handle(event)
                }
            },
            eventTypes.count, &eventTypes,
            Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard handlerStatus == noErr else {
            log.error("Failed to install event handler for \(key.name): macOS \(handlerStatus)")
            throw CaptureError("Could not set up \(key.name) (macOS \(handlerStatus)).")
        }

        let keyStatus = RegisterEventHotKey(
            UInt32(kVK_Space), key.modifiers, identifier, target,
            OptionBits(kEventHotKeyExclusive), &hotKey
        )
        guard keyStatus == noErr else {
            if let handler { RemoveEventHandler(handler) }
            handler = nil
            if keyStatus == eventHotKeyExistsErr {
                log.error("Dictation shortcut \(key.name) is already in use")
                throw CaptureError("\(key.name) is already in use. Choose another shortcut.")
            }
            log.error("Failed to register hot key \(key.name): macOS \(keyStatus)")
            throw CaptureError("\(key.name) could not be registered (macOS \(keyStatus)).")
        }
        log.info("Dictation shortcut \(key.name) registered successfully")
    }

    private func handle(_ event: EventRef) -> OSStatus {
        var eventIdentifier = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &eventIdentifier
        )
        guard status == noErr, eventIdentifier.signature == identifier.signature,
              eventIdentifier.id == identifier.id else { return OSStatus(eventNotHandledErr) }

        switch GetEventKind(event) {
        case UInt32(kEventHotKeyPressed):
            guard !isPressed else { return noErr }
            isPressed = true
            onPress()
        case UInt32(kEventHotKeyReleased):
            guard isPressed else { return noErr }
            isPressed = false
            onRelease()
        default:
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    isolated deinit {
        log.info("Unregistering dictation shortcut: \(self.key.name)")
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}

@MainActor
final class DictationCancelMonitor {
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var localMonitor: Any?
    private var onCancel: (@MainActor () -> Void)?
    private let identifier = EventHotKeyID(signature: 0x41436170, id: 0x455343)

    func start(onCancel: @escaping @MainActor () -> Void) {
        stop()
        self.onCancel = onCancel

        let target = GetEventDispatcherTarget()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            target,
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    let monitor = Unmanaged<DictationCancelMonitor>.fromOpaque(context).takeUnretainedValue()
                    return monitor.handle(event)
                }
            },
            1, &eventType,
            Unmanaged.passUnretained(self).toOpaque(), &handler
        )

        if handlerStatus == noErr {
            let keyStatus = RegisterEventHotKey(
                UInt32(kVK_Escape), 0, identifier, target,
                OptionBits(kEventHotKeyExclusive), &hotKey
            )
            if keyStatus != noErr {
                log.error("Failed to register Escape hotkey: \(keyStatus)")
            }
        } else {
            log.error("Failed to install Escape event handler: \(handlerStatus)")
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                self?.triggerCancel()
                return nil
            }
            return event
        }
    }

    func stop() {
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        onCancel = nil
    }

    private func triggerCancel() {
        let callback = onCancel
        stop()
        callback?()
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

        DispatchQueue.main.async { [weak self] in
            self?.triggerCancel()
        }
        return noErr
    }

    isolated deinit {
        stop()
    }
}

@MainActor
final class CaptureShortcut {
    static let symbols = "⌥⇧R"
    static let name = "Option–Shift–R"

    private let identifier = EventHotKeyID(signature: 0x41436170, id: 0x524543) // 'ACap', 'REC'
    private let onToggle: @MainActor () -> Void
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    init(onToggle: @escaping @MainActor () -> Void) throws {
        log.info("Registering capture shortcut: \(Self.name)")
        self.onToggle = onToggle
        let target = GetEventDispatcherTarget()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            target,
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    let shortcut = Unmanaged<CaptureShortcut>.fromOpaque(context).takeUnretainedValue()
                    return shortcut.handle(event)
                }
            },
            1, &eventType,
            Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard handlerStatus == noErr else {
            log.error("Failed to install event handler for CaptureShortcut: macOS \(handlerStatus)")
            throw CaptureError("Could not set up recording shortcut (macOS \(handlerStatus)).")
        }

        let modifiers = UInt32(optionKey | shiftKey)
        let keyStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_R), modifiers, identifier, target,
            OptionBits(kEventHotKeyExclusive), &hotKey
        )
        guard keyStatus == noErr else {
            if let handler { RemoveEventHandler(handler) }
            handler = nil
            if keyStatus == eventHotKeyExistsErr {
                log.error("Capture shortcut \(Self.symbols) is already in use")
                throw CaptureError("\(Self.symbols) is already in use.")
            }
            log.error("Failed to register hot key \(Self.symbols): macOS \(keyStatus)")
            throw CaptureError("\(Self.symbols) could not be registered (macOS \(keyStatus)).")
        }
        log.info("CaptureShortcut (\(Self.symbols)) registered successfully")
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

        onToggle()
        return noErr
    }

    isolated deinit {
        log.info("Unregistering capture shortcut")
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}

