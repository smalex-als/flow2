import AppKit
import Carbon

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotKeyManagers: [GlobalHotKeyManager] = []
    private var modifierMonitor: ModifierHotKeyMonitor?
    private var registeredShortcuts: [HotKeyBinding]?
    private weak var viewModel: AppViewModel?
    private var configurationObserver: NSObjectProtocol?
    private var windowObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Closing is caught per window, but opening is not: an accessory app's window does not
        // become key on its own, so the activation that the menu bar performs alongside it is what
        // signals a window is on screen again.
        let triggers: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.willCloseNotification,
            NSApplication.didBecomeActiveNotification
        ]

        for name in triggers {
            windowObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                    // At willClose the window is still listed and still visible, so the decision has
                    // to wait for the run loop to catch up with the close.
                    Task { @MainActor in
                        AppDelegate.updateActivationPolicy()
                    }
                }
            )
        }

        Self.updateActivationPolicy()
        Task { @MainActor in
            ApplicationInstaller.offerIfNeeded()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Retry if the user just enabled Accessibility in System Settings.
        if modifierMonitor == nil && viewModel?.isRecording == false {
            updateHotKeyRegistration()
        }
    }

    /// Dictation is a menu bar job, so Flow2 stays out of the Dock and the app switcher while it is
    /// only listening for a shortcut. An open window makes it a regular app again — without that,
    /// `.accessory` costs the menu bar, and with it the editing shortcuts that Settings needs to
    /// paste an API key.
    private static func updateActivationPolicy() {
        let hasVisibleWindow = NSApp.windows.contains { window in
            window.isVisible && window.styleMask.contains(.titled) && !(window is NSPanel)
        }

        let policy: NSApplication.ActivationPolicy = hasVisibleWindow ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }

        NSApp.setActivationPolicy(policy)
        if policy == .regular {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func installHotKeyIfNeeded(using viewModel: AppViewModel) {
        self.viewModel = viewModel
        installConfigurationObserverIfNeeded()
        updateHotKeyRegistration()
    }

    private func installConfigurationObserverIfNeeded() {
        guard configurationObserver == nil else { return }
        configurationObserver = NotificationCenter.default.addObserver(forName: .flow2ConfigurationDidChange,
                                                                       object: nil,
                                                                       queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateHotKeyRegistration()
            }
        }
    }

    private func updateHotKeyRegistration() {
        guard let viewModel else { return }

        let requests = viewModel.configuration.hotKeyBindings

        // Settings save on every edit, and tearing the hotkeys down while one is held would drop its
        // release event and leave a recording running. Unrelated changes must not touch them.
        guard requests != registeredShortcuts || !viewModel.failedHotKeyModes.isEmpty else { return }
        registeredShortcuts = requests

        modifierMonitor?.unregister()
        modifierMonitor = nil
        hotKeyManagers = []

        var statusParts: [String] = []
        var failedModes: Set<DictationMode> = []

        let press: (HotKeyBinding) -> Void = { [weak viewModel] binding in
            Task { @MainActor in await viewModel?.startRecordingFromHotKey(binding) }
        }
        let release: (HotKeyShortcut, Bool) -> Void = { [weak viewModel] shortcut, discard in
            Task { @MainActor in await viewModel?.stopRecordingFromHotKey(shortcut, discard: discard) }
        }

        let modifiers = requests.filter { $0.shortcut.isStandaloneModifier }
        if !modifiers.isEmpty {
            let monitor = ModifierHotKeyMonitor(bindings: modifiers, onPress: press, onRelease: release)
            if monitor.register() {
                modifierMonitor = monitor
                statusParts += modifiers.map { "\($0.shortcut.displayName) \($0.mode.shortDescription)" }
            } else {
                failedModes.formUnion(modifiers.map(\.mode))
                statusParts.append("Enable Accessibility for Flow2 to use single modifier shortcuts.")
            }
        }

        for (index, request) in requests.enumerated() where !request.shortcut.isStandaloneModifier {
            let manager = GlobalHotKeyManager(shortcut: request.shortcut, hotKeyID: UInt32(index + 1))
            manager.onHotKeyPressed = { [weak self] in
                // Carbon can claim a combination before the event monitors see its keyDown.
                self?.modifierMonitor?.handle(.interrupted)
                press(request)
            }
            manager.onHotKeyReleased = { release(request.shortcut, false) }

            do {
                try manager.register()
                hotKeyManagers.append(manager)
                statusParts.append("\(request.shortcut.displayName) \(request.mode.shortDescription)")
            } catch {
                failedModes.insert(request.mode)
                statusParts.append("\(request.shortcut.displayName) failed: \(error.localizedDescription)")
            }
        }

        viewModel.updateHotKeyStatus(statusParts.joined(separator: " · "), failedModes: failedModes)
    }
}

enum GlobalHotKeyError: LocalizedError {
    case eventHandlerInstallFailed(OSStatus)
    case registrationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .eventHandlerInstallFailed(let status):
            return "Could not install hotkey event handler (\(status))."
        case .registrationFailed(let status):
            return "Could not register global hotkey (\(status))."
        }
    }
}

final class GlobalHotKeyManager {
    var onHotKeyPressed: (() -> Void)?
    var onHotKeyReleased: (() -> Void)?

    private let shortcut: HotKeyShortcut
    private let hotKeyID: UInt32
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var isPressed = false

    init(shortcut: HotKeyShortcut, hotKeyID: UInt32) {
        self.shortcut = shortcut
        self.hotKeyID = hotKeyID
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
    }

    func register() throws {
        guard hotKeyRef == nil else { return }

        var eventSpecs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]

        // Every manager installs its own handler on the shared application target, and Carbon stops
        // walking the handler chain as soon as one returns noErr. Events for other hotkey IDs must
        // report eventNotHandledErr, otherwise the last installed handler swallows them all.
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            return manager.handleHotKeyEvent(event) ? noErr : OSStatus(eventNotHandledErr)
        }, eventSpecs.count, &eventSpecs, UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()), &eventHandler)

        guard installStatus == noErr else {
            throw GlobalHotKeyError.eventHandlerInstallFailed(installStatus)
        }

        let eventHotKeyID = EventHotKeyID(signature: OSType(0x464C4F57), id: hotKeyID)
        let registerStatus = RegisterEventHotKey(shortcut.keyCode,
                                                 UInt32(carbonModifiers(for: shortcut.modifiers)),
                                                 eventHotKeyID,
                                                 GetApplicationEventTarget(),
                                                 0,
                                                 &hotKeyRef)

        guard registerStatus == noErr else {
            throw GlobalHotKeyError.registrationFailed(registerStatus)
        }
    }

    /// Returns whether this manager owns the event, so the caller can pass unclaimed events along
    /// the Carbon handler chain to the manager that does own them.
    private func handleHotKeyEvent(_ event: EventRef?) -> Bool {
        guard let event else { return false }

        var receivedHotKeyID = EventHotKeyID()
        let status = GetEventParameter(event,
                                       EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID),
                                       nil,
                                       MemoryLayout<EventHotKeyID>.size,
                                       nil,
                                       &receivedHotKeyID)

        guard status == noErr, receivedHotKeyID.id == hotKeyID else { return false }

        let kind = GetEventKind(event)
        switch kind {
        case UInt32(kEventHotKeyPressed):
            guard !isPressed else { return true }
            isPressed = true
            onHotKeyPressed?()
            return true
        case UInt32(kEventHotKeyReleased):
            guard isPressed else { return true }
            isPressed = false
            onHotKeyReleased?()
            return true
        default:
            return false
        }
    }

    private func carbonModifiers(for modifiers: HotKeyModifiers) -> Int {
        var result = 0
        if modifiers.contains(.command) {
            result |= cmdKey
        }
        if modifiers.contains(.option) {
            result |= optionKey
        }
        if modifiers.contains(.control) {
            result |= controlKey
        }
        if modifiers.contains(.shift) {
            result |= shiftKey
        }
        return result
    }
}
