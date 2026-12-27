import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Global hotkey manager supporting Hold-to-Talk AND Double-Tap Long Recording across TWO backends:
///
/// 1. **Zero-Permission Carbon `RegisterEventHotKey`** (`⌥ + Space`, `⌃ + Space` + `+⇧` Command Mode):
///    Works on locked-down / corporate MDM Macs with ZERO Accessibility or Input Monitoring permissions.
///    Hold to talk, release to commit immediately; `Esc` cancels while holding.
///    Double-tap starts Long Recording mode; press once more to stop.
///
/// 2. **Accessibility `CGEventTap`** (`Right Option`, `Fn`, `Right Command`):
///    Single-modifier hold-to-talk when Accessibility permission is available.
///    Automatically cancels if another key is pressed (e.g. `⌥ + ←`) so normal shortcuts never misfire.
///    Double-tap starts Long Recording mode; tap once more (without another key) to stop.
final class HotkeyManager {
    var hotkey: HotkeyChoice = .rightOption

    var isLongRecordingMode: Bool = false {
        didSet {
            if isLongRecordingMode != oldValue {
                lastQuickTapReleaseAt = 0
                lastCarbonQuickTapReleaseAt = 0
                pendingTap2ColdGate?.cancel()
                pendingTap2ColdGate = nil
                longStopPressed = false
                longStopInvalidated = false
                if isLongRecordingMode {
                    unregisterEscapeHotKey()
                }
            }
        }
    }

    var onPressStart: ((_ isCommand: Bool, _ pressContext: HotkeyPressContext) -> Void)?
    var onReleaseCommit: ((_ releasedAt: Double) -> Void)?
    var onCancel: (() -> Void)?
    var onLongRecordStart: ((_ pressContext: HotkeyPressContext) -> Void)?
    var onLongRecordStop: (() -> Void)?

    // Synchronous per-press cold LLM gates updated on the main run loop BEFORE DispatchQueue.main.async.
    private var activePressColdGate: ColdLLMGate?
    private var pendingTap2ColdGate: ColdLLMGate?

    // CGEventTap state
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isHeld = false
    private var heldWasCommand = false
    private var pressStartedAt: TimeInterval = 0
    private var lastQuickTapReleaseAt: TimeInterval = 0
    private var suppressReleaseForLongToggle = false
    private var longStopPressed = false
    private var longStopInvalidated = false

    // Carbon RegisterEventHotKey state
    private var carbonHandlerRef: EventHandlerRef?
    private var dictateHotKeyRef: EventHotKeyRef?
    private var commandHotKeyRef: EventHotKeyRef?
    private var escapeHotKeyRef: EventHotKeyRef?
    private var carbonHeld = false
    private var carbonHeldWasCommand = false
    private var carbonPressedAt: TimeInterval = 0
    private var lastCarbonQuickTapReleaseAt: TimeInterval = 0
    private var carbonSuppressRelease = false

    private let minimumHoldSeconds: TimeInterval = 0.16
    private let doubleTapMaxHoldSeconds: TimeInterval = 0.28
    private let doubleTapMaxGapSeconds: TimeInterval = 0.42

    private static let hotKeySignature: OSType = 0x534F5454 // 'SOTT'
    private static let dictateHotKeyID: UInt32 = 1
    private static let commandHotKeyID: UInt32 = 2
    private static let escapeHotKeyID: UInt32 = 3

    var isRunning: Bool {
        eventTap != nil || dictateHotKeyRef != nil
    }

    @discardableResult
    func start() -> Bool {
        stop()
        if hotkey.requiresAccessibility {
            return startEventTap()
        } else {
            return startCarbonHotKeys()
        }
    }

    func stop() {
        activePressColdGate?.cancel()
        activePressColdGate = nil
        pendingTap2ColdGate?.cancel()
        pendingTap2ColdGate = nil
        stopEventTap()
        stopCarbonHotKeys()
        lastQuickTapReleaseAt = 0
        lastCarbonQuickTapReleaseAt = 0
    }

    func resetSessionState(cancelActiveColdGate: Bool = true, detachGate: ColdLLMGate? = nil) {
        isHeld = false
        heldWasCommand = false
        carbonHeld = false
        carbonHeldWasCommand = false
        longStopPressed = false
        longStopInvalidated = false
        unregisterEscapeHotKey()
        // Keep `pendingTap2ColdGate` and `lastQuickTapReleaseAt` intact so quick-tap double-tap works.
        if let gate = activePressColdGate {
            if cancelActiveColdGate {
                activePressColdGate = nil
                gate.cancel()
            } else if detachGate == nil || gate === detachGate {
                activePressColdGate = nil
            }
        }
    }

    /// Captures frontmost app identity, pasteboard change count, and (for hotkey dictations)
    /// a synchronous `ColdLLMGate` directly on the main run loop before `DispatchQueue.main.async`.
    private func capturePressContext(
        origin: ColdLLMGateOrigin,
        pressedAt: Double = CFAbsoluteTimeGetCurrent()
    ) -> HotkeyPressContext {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let gate: ColdLLMGate?
        switch origin {
        case .commandHotkey, .dictationHotkey:
            if let stale = activePressColdGate {
                activePressColdGate = nil
                stale.cancel()
            }
            let created = ColdLLMGate(
                pressAt: pressedAt,
                origin: origin,
                minimumHoldSeconds: minimumHoldSeconds,
                doubleTapMaxHoldSeconds: doubleTapMaxHoldSeconds,
                doubleTapMaxGapSeconds: doubleTapMaxGapSeconds + 0.02
            )
            activePressColdGate = created
            gate = created
        case .manual:
            gate = nil
        }
        return HotkeyPressContext(
            pressedAt: pressedAt,
            appPID: frontmost?.processIdentifier,
            bundleID: frontmost?.bundleIdentifier ?? "",
            appName: frontmost?.localizedName ?? "",
            pasteboardChangeCount: NSPasteboard.general.changeCount,
            origin: origin,
            coldLLMGate: gate
        )
    }

    // MARK: - Backend 1: Zero-Permission Carbon RegisterEventHotKey (Pure Hold-to-Talk)

    private func startCarbonHotKeys() -> Bool {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let eventRef, let userData else { return noErr }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                mgr.handleCarbonEvent(eventRef)
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            userData,
            &carbonHandlerRef
        )
        guard installStatus == noErr else { return false }

        let baseMods = hotkey.carbonModifiers
        let dictID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.dictateHotKeyID)
        let s1 = RegisterEventHotKey(
            UInt32(kVK_Space),
            baseMods,
            dictID,
            GetApplicationEventTarget(),
            0,
            &dictateHotKeyRef
        )
        if s1 != noErr {
            stopCarbonHotKeys()
            return false
        }

        let cmdID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.commandHotKeyID)
        _ = RegisterEventHotKey(
            UInt32(kVK_Space),
            baseMods | UInt32(shiftKey),
            cmdID,
            GetApplicationEventTarget(),
            0,
            &commandHotKeyRef
        )
        return true
    }

    private func stopCarbonHotKeys() {
        unregisterEscapeHotKey()
        if let ref = dictateHotKeyRef {
            UnregisterEventHotKey(ref)
            dictateHotKeyRef = nil
        }
        if let ref = commandHotKeyRef {
            UnregisterEventHotKey(ref)
            commandHotKeyRef = nil
        }
        if let handler = carbonHandlerRef {
            RemoveEventHandler(handler)
            carbonHandlerRef = nil
        }
        carbonHeld = false
    }

    private func registerEscapeHotKey() {
        guard escapeHotKeyRef == nil else { return }
        let escID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.escapeHotKeyID)
        _ = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            escID,
            GetApplicationEventTarget(),
            0,
            &escapeHotKeyRef
        )
    }

    private func unregisterEscapeHotKey() {
        if let ref = escapeHotKeyRef {
            UnregisterEventHotKey(ref)
            escapeHotKeyRef = nil
        }
    }

    private func handleCarbonEvent(_ event: EventRef) {
        var hkID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hkID
        )
        guard status == noErr, hkID.signature == Self.hotKeySignature else { return }

        let kind = GetEventKind(event)
        if hkID.id == Self.escapeHotKeyID {
            if kind == UInt32(kEventHotKeyPressed) && carbonHeld {
                carbonHeld = false
                carbonHeldWasCommand = false
                lastCarbonQuickTapReleaseAt = 0
                unregisterEscapeHotKey()
                activePressColdGate?.cancel()
                activePressColdGate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            }
            return
        }

        let isCommand = (hkID.id == Self.commandHotKeyID)
        let now = CFAbsoluteTimeGetCurrent()

        if isLongRecordingMode {
            guard !isCommand else { return }
            if kind == UInt32(kEventHotKeyPressed) {
                guard !carbonSuppressRelease else { return }
                carbonSuppressRelease = true
                lastCarbonQuickTapReleaseAt = 0
                pendingTap2ColdGate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onLongRecordStop?()
                }
            } else if kind == UInt32(kEventHotKeyReleased) {
                carbonSuppressRelease = false
            }
            return
        }

        if kind == UInt32(kEventHotKeyPressed) {
            guard !carbonHeld && !carbonSuppressRelease else { return }
            if !isCommand, lastCarbonQuickTapReleaseAt > 0, (now - lastCarbonQuickTapReleaseAt) <= doubleTapMaxGapSeconds {
                lastCarbonQuickTapReleaseAt = 0
                carbonSuppressRelease = true
                pendingTap2ColdGate?.cancel()
                pendingTap2ColdGate = nil
                activePressColdGate?.cancel()
                activePressColdGate = nil
                let ctx = capturePressContext(origin: .manual, pressedAt: now)
                DispatchQueue.main.async { [weak self] in
                    self?.onLongRecordStart?(ctx)
                }
                return
            }
            pendingTap2ColdGate = nil
            carbonHeld = true
            carbonHeldWasCommand = isCommand
            carbonPressedAt = now
            registerEscapeHotKey()
            let ctx = capturePressContext(origin: isCommand ? .commandHotkey : .dictationHotkey, pressedAt: now)
            DispatchQueue.main.async { [weak self] in
                self?.onPressStart?(isCommand, ctx)
            }
        } else if kind == UInt32(kEventHotKeyReleased) {
            if carbonSuppressRelease {
                carbonSuppressRelease = false
                return
            }
            guard carbonHeld else { return }
            let wasCommand = carbonHeldWasCommand
            carbonHeld = false
            carbonHeldWasCommand = false
            unregisterEscapeHotKey()
            let releasedAt = now
            let heldFor = releasedAt - carbonPressedAt
            if !wasCommand && heldFor <= doubleTapMaxHoldSeconds {
                lastCarbonQuickTapReleaseAt = releasedAt
            } else {
                lastCarbonQuickTapReleaseAt = 0
            }
            if heldFor < minimumHoldSeconds {
                activePressColdGate?.cancel()
                activePressColdGate = nil
                pendingTap2ColdGate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            } else {
                activePressColdGate?.markReleased(at: releasedAt)
                if !wasCommand && heldFor <= doubleTapMaxHoldSeconds {
                    pendingTap2ColdGate = activePressColdGate
                } else {
                    pendingTap2ColdGate = nil
                }
                activePressColdGate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onReleaseCommit?(releasedAt)
                }
            }
        }
    }

    // MARK: - Backend 2: Accessibility CGEventTap (Single Modifier Hold-to-Talk)

    private func startEventTap() -> Bool {
        // Gate strictly on Accessibility before creating the tap. Once Accessibility is granted,
        // macOS TCC also satisfies kTCCServiceListenEvent without prompting for Input Monitoring,
        // and keeping `.listenOnly` avoids putting the main run loop synchronously in the global
        // keyboard event pipeline.
        guard ContextAndPaste.accessibilityAuthorized(prompt: false) else {
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                mgr.handleTapEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    private func stopEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        isHeld = false
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if ContextAndPaste.accessibilityAuthorized(prompt: false), let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            } else {
                let wasHeld = isHeld
                activePressColdGate?.cancel()
                activePressColdGate = nil
                stopEventTap()
                if wasHeld {
                    DispatchQueue.main.async { [weak self] in
                        self?.onCancel?()
                    }
                }
            }
            return
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyDown {
            // In Long Recording mode, ignore general keystrokes (including Esc) and only invalidate
            // a pending modifier stop-tap if another key was chorded (e.g. Option+Arrow).
            if isLongRecordingMode {
                if longStopPressed {
                    longStopInvalidated = true
                }
                return
            }
            // Cancel hold-to-talk on Esc OR if user pressed another key (e.g. Option+Arrow shortcut)
            if isHeld {
                isHeld = false
                heldWasCommand = false
                lastQuickTapReleaseAt = 0
                activePressColdGate?.cancel()
                activePressColdGate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            }
            return
        }

        guard type == .flagsChanged else { return }
        guard keyCode == hotkey.keyCode else { return }

        let flags = event.flags
        let pressedNow: Bool
        switch hotkey {
        case .rightOption:
            pressedNow = flags.contains(.maskAlternate)
        case .fnKey:
            pressedNow = flags.contains(.maskSecondaryFn)
        case .rightCommand:
            pressedNow = flags.contains(.maskCommand)
        case .optionSpace, .controlSpace:
            return
        }

        let now = CFAbsoluteTimeGetCurrent()

        if isLongRecordingMode {
            if pressedNow {
                if !suppressReleaseForLongToggle {
                    longStopPressed = true
                    longStopInvalidated = flags.contains(.maskShift)
                }
            } else {
                if suppressReleaseForLongToggle {
                    suppressReleaseForLongToggle = false
                    return
                }
                if longStopPressed {
                    let shouldStop = !longStopInvalidated
                    longStopPressed = false
                    longStopInvalidated = false
                    if shouldStop {
                        lastQuickTapReleaseAt = 0
                        pendingTap2ColdGate = nil
                        DispatchQueue.main.async { [weak self] in
                            self?.onLongRecordStop?()
                        }
                    }
                }
            }
            return
        }

        if pressedNow && !isHeld {
            let isCommand = flags.contains(.maskShift)
            if !isCommand, lastQuickTapReleaseAt > 0, (now - lastQuickTapReleaseAt) <= doubleTapMaxGapSeconds {
                lastQuickTapReleaseAt = 0
                suppressReleaseForLongToggle = true
                pendingTap2ColdGate?.cancel()
                pendingTap2ColdGate = nil
                activePressColdGate?.cancel()
                activePressColdGate = nil
                let ctx = capturePressContext(origin: .manual, pressedAt: now)
                DispatchQueue.main.async { [weak self] in
                    self?.onLongRecordStart?(ctx)
                }
                return
            }
            pendingTap2ColdGate = nil
            isHeld = true
            heldWasCommand = isCommand
            pressStartedAt = now
            let ctx = capturePressContext(origin: isCommand ? .commandHotkey : .dictationHotkey, pressedAt: now)
            DispatchQueue.main.async { [weak self] in
                self?.onPressStart?(isCommand, ctx)
            }
        } else if !pressedNow {
            if suppressReleaseForLongToggle {
                suppressReleaseForLongToggle = false
                return
            }
            guard isHeld else { return }
            let wasCommand = heldWasCommand
            isHeld = false
            heldWasCommand = false
            let releasedAt = now
            let heldFor = releasedAt - pressStartedAt
            if !wasCommand && heldFor <= doubleTapMaxHoldSeconds {
                lastQuickTapReleaseAt = releasedAt
            } else {
                lastQuickTapReleaseAt = 0
            }
            if heldFor < minimumHoldSeconds {
                activePressColdGate?.cancel()
                activePressColdGate = nil
                pendingTap2ColdGate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            } else {
                activePressColdGate?.markReleased(at: releasedAt)
                if !wasCommand && heldFor <= doubleTapMaxHoldSeconds {
                    pendingTap2ColdGate = activePressColdGate
                } else {
                    pendingTap2ColdGate = nil
                }
                activePressColdGate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onReleaseCommit?(releasedAt)
                }
            }
        }
    }
}
