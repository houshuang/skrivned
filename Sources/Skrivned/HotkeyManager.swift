import AppKit
import Foundation

struct HotkeyBinding {
    let keyCode: UInt16
    let requiredModifiers: UInt64
    let onKeyDown: () -> Void
    let onKeyUp: () -> Void
    /// When set, the key passes through untouched unless this returns true,
    /// so ordinary shortcuts like ⌘F can be borrowed only while dictating.
    let isActive: (() -> Bool)?
    /// Require exactly these modifiers, so ⌘⇧F still reaches the app.
    let exactModifiers: Bool
    var modifierPressed: Bool = false
    var swallowedKeyDown: Bool = false
}

class HotkeyManager {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var bindings: [UInt16: HotkeyBinding] = [:]

    private static let modifierMask: UInt64 = (1 << 17) | (1 << 18) | (1 << 19) | (1 << 20)

    func addBinding(
        keyCode: UInt16,
        modifiers: UInt64 = 0,
        exactModifiers: Bool = false,
        isActive: (() -> Bool)? = nil,
        onKeyDown: @escaping () -> Void,
        onKeyUp: @escaping () -> Void
    ) {
        bindings[keyCode] = HotkeyBinding(
            keyCode: keyCode,
            requiredModifiers: modifiers,
            onKeyDown: onKeyDown,
            onKeyUp: onKeyUp,
            isActive: isActive,
            exactModifiers: exactModifiers
        )
    }

    func start() {
        let eventMask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                return manager.handleCGEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            Log.error("Failed to create CGEventTap — check Accessibility permissions")
            return
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        let keys = bindings.keys.map { String($0) }.joined(separator: ", ")
        Log.info("CGEventTap installed for keyCodes: \(keys)")
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            eventTap = nil
            runLoopSource = nil
        }
        bindings.removeAll()
    }

    private func handleCGEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let eventKeyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))

        guard bindings[eventKeyCode] != nil else {
            return Unmanaged.passUnretained(event)
        }

        if isModifierOnlyKey(eventKeyCode) {
            guard type == .flagsChanged else { return Unmanaged.passUnretained(event) }

            let flags = event.flags.rawValue

            if bindings[eventKeyCode]!.modifierPressed {
                bindings[eventKeyCode]!.modifierPressed = false
                let handler = bindings[eventKeyCode]!.onKeyUp
                DispatchQueue.main.async { handler() }
            } else {
                if bindings[eventKeyCode]!.requiredModifiers != 0 {
                    let currentMods = UInt64(flags) & 0x00FF0000
                    guard currentMods & bindings[eventKeyCode]!.requiredModifiers == bindings[eventKeyCode]!.requiredModifiers else {
                        return Unmanaged.passUnretained(event)
                    }
                }
                bindings[eventKeyCode]!.modifierPressed = true
                let handler = bindings[eventKeyCode]!.onKeyDown
                DispatchQueue.main.async { handler() }
            }
            return nil
        } else if bindings[eventKeyCode]!.isActive != nil || bindings[eventKeyCode]!.exactModifiers {
            return handleConditionalKey(eventKeyCode, type: type, event: event)
        } else {
            if bindings[eventKeyCode]!.requiredModifiers != 0 {
                let currentMods = UInt64(event.flags.rawValue) & 0x00FF0000
                guard currentMods & bindings[eventKeyCode]!.requiredModifiers == bindings[eventKeyCode]!.requiredModifiers else {
                    return Unmanaged.passUnretained(event)
                }
            }
            if type == .keyDown {
                let handler = bindings[eventKeyCode]!.onKeyDown
                DispatchQueue.main.async { handler() }
            } else if type == .keyUp {
                let handler = bindings[eventKeyCode]!.onKeyUp
                DispatchQueue.main.async { handler() }
            }
            return nil
        }
    }

    /// The tap callback runs on the main run loop, so `isActive` can read
    /// main-thread state directly.
    private func handleConditionalKey(_ keyCode: UInt16, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let binding = bindings[keyCode]!

        if type == .keyUp {
            // Swallow the keyUp only if its keyDown was ours; otherwise the
            // app would see a keyUp with no matching keyDown, or miss one.
            guard binding.swallowedKeyDown else { return Unmanaged.passUnretained(event) }
            bindings[keyCode]!.swallowedKeyDown = false
            let handler = binding.onKeyUp
            DispatchQueue.main.async { handler() }
            return nil
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }

        let currentMods = UInt64(event.flags.rawValue) & HotkeyManager.modifierMask
        let modsMatch = binding.exactModifiers
            ? currentMods == binding.requiredModifiers
            : currentMods & binding.requiredModifiers == binding.requiredModifiers
        guard modsMatch, binding.isActive?() ?? true else {
            return Unmanaged.passUnretained(event)
        }

        bindings[keyCode]!.swallowedKeyDown = true
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            let handler = binding.onKeyDown
            DispatchQueue.main.async { handler() }
        }
        return nil
    }

    private func isModifierOnlyKey(_ code: UInt16) -> Bool {
        return [54, 55, 56, 58, 59, 60, 61, 62, 63].contains(code)
    }
}
