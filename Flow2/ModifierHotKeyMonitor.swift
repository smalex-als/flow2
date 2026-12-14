import AppKit
import Carbon
import IOKit.hidsystem

/// Only standalone right-side presses qualify. The shared Command/Control flag stays set
/// when both sides are held, so also check the device-specific left-side bit.
enum ModifierKeyEvent: Equatable {
    case down(HotKeyShortcut)
    case up(HotKeyShortcut)
    case interrupted

    init(_ event: NSEvent) {
        guard event.type == .flagsChanged else {
            self = .interrupted
            return
        }

        let shortcut: HotKeyShortcut
        let flag: NSEvent.ModifierFlags
        let leftMask: UInt
        switch Int(event.keyCode) {
        case kVK_RightControl:
            (shortcut, flag, leftMask) = (.rightControl, .control, UInt(NX_DEVICELCTLKEYMASK))
        case kVK_RightCommand:
            (shortcut, flag, leftMask) = (.rightCommand, .command, UInt(NX_DEVICELCMDKEYMASK))
        default:
            self = .interrupted
            return
        }

        let flags = event.modifierFlags
        let held = flags.intersection([.control, .shift, .command, .option, .function])
        if held.isEmpty {
            self = .up(shortcut)
        } else if held == flag && flags.rawValue & leftMask == 0 {
            self = .down(shortcut)
        } else {
            self = .interrupted
        }
    }
}

@MainActor
final class ModifierHotKeyMonitor {
    private let bindings: [HotKeyShortcut: HotKeyBinding]
    private let onPress: (HotKeyBinding) -> Void
    private let onRelease: (HotKeyShortcut, Bool) -> Void
    private var monitors: [Any] = []
    private var held: HotKeyShortcut?

    init(bindings: [HotKeyBinding],
         onPress: @escaping (HotKeyBinding) -> Void,
         onRelease: @escaping (HotKeyShortcut, Bool) -> Void) {
        self.bindings = Dictionary(bindings.map { ($0.shortcut, $0) }, uniquingKeysWith: { first, _ in first })
        self.onPress = onPress
        self.onRelease = onRelease
    }

    func register() -> Bool {
        guard AXIsProcessTrusted() || CGPreflightListenEventAccess() else { return false }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        guard let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event)
        }) else { return false }
        guard let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let capturing = (NSApp.keyWindow?.firstResponder as? HotKeyRecorderButton)?.isCapturing == true
            if capturing {
                self?.handle(.interrupted)
            } else {
                self?.handle(event)
            }
            return event
        }) else {
            NSEvent.removeMonitor(global)
            return false
        }
        monitors = [global, local]
        return true
    }

    func unregister() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        handle(.interrupted)
    }

    func handle(_ event: NSEvent) {
        guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != TextInsertionService.insertionEventTag else { return }
        handle(ModifierKeyEvent(event))
    }

    func handle(_ event: ModifierKeyEvent) {
        if let held {
            guard event != .down(held) else { return }
            self.held = nil
            onRelease(held, event != .up(held))
            return
        }

        guard case .down(let key) = event, let binding = bindings[key] else { return }
        held = key
        onPress(binding)
    }
}
