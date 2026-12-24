import MumboCore
import SwiftUI
#if os(macOS)
import AppKit
import CoreGraphics
#endif

/// Draggable floating circular Push-to-Talk button migrated from NeoMumble's `PTTButton.swift`.
public struct PTTButton: View {
    public let isEnabled: Bool
    public let onTransmitChanged: (Bool) -> Void

    @State private var isPressed = false
    @State private var offset: CGSize = .zero
    @GestureState private var dragOffset: CGSize = .zero

    public init(
        isEnabled: Bool,
        onTransmitChanged: @escaping (Bool) -> Void
    ) {
        self.isEnabled = isEnabled
        self.onTransmitChanged = onTransmitChanged
    }

    public var body: some View {
        if isEnabled {
            GeometryReader { geometry in
                ZStack {
                    Circle()
                        .fill(isPressed ? Color.red : Color.accentColor)
                        .frame(width: 76, height: 76)
                        .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 4)
                        .scaleEffect(isPressed ? 1.1 : 1.0)
                        .animation(.spring(response: 0.18, dampingFraction: 0.72), value: isPressed)

                    Image(systemName: isPressed ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("Push to Talk")
                .accessibilityHint("Hold to transmit audio")
                .position(
                    x: geometry.size.width / 2 + offset.width + dragOffset.width,
                    y: max(60, geometry.size.height - 96) + offset.height + dragOffset.height
                )
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($dragOffset) { value, state, _ in
                            state = value.translation
                        }
                        .onChanged { _ in
                            if !isPressed {
                                startTransmitting()
                            }
                        }
                        .onEnded { value in
                            stopTransmitting()
                            offset.width += value.translation.width
                            offset.height += value.translation.height
                        }
                )
            }
            .onDisappear {
                stopTransmitting()
            }
        }
    }

    private func startTransmitting() {
        isPressed = true
        InteractionFeedback.heavy()
        onTransmitChanged(true)
    }

    private func stopTransmitting() {
        guard isPressed else { return }
        isPressed = false
        onTransmitChanged(false)
    }
}

#if os(macOS)
/// Helper for macOS Input Monitoring / Accessibility permissions required for global `CGEventTap`.
public enum MacOSInputMonitoringPermissions {
    public static func currentStatus() -> MumboPTTPermissionStatus {
        if CGPreflightListenEventAccess() {
            return .granted
        }
        return .denied
    }

    @discardableResult
    public static func requestAccess() -> Bool {
        CGRequestListenEventAccess()
    }

    public static func openInputMonitoringSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    public static func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

/// Converts macOS `CGEvent` / `NSEvent` inputs into normalized `MumboPTTInputEvent` values.
enum MacOSPTTEventConverter {
    // Documented NX device-dependent modifier masks (IOKit/hidsystem/IOLLEvent.h).
    private static let nxDeviceLeftControl: UInt64  = 0x0000_0001
    private static let nxDeviceLeftShift: UInt64    = 0x0000_0002
    private static let nxDeviceRightShift: UInt64   = 0x0000_0004
    private static let nxDeviceLeftCommand: UInt64  = 0x0000_0008
    private static let nxDeviceRightCommand: UInt64 = 0x0000_0010
    private static let nxDeviceLeftOption: UInt64   = 0x0000_0020
    private static let nxDeviceRightOption: UInt64  = 0x0000_0040
    private static let nxDeviceRightControl: UInt64 = 0x0000_2000

    static func modifierFlags(from cgFlags: CGEventFlags) -> MumboPTTModifierFlags {
        var result: MumboPTTModifierFlags = []
        if cgFlags.contains(.maskControl) { result.insert(.control) }
        if cgFlags.contains(.maskAlternate) { result.insert(.option) }
        if cgFlags.contains(.maskShift) { result.insert(.shift) }
        if cgFlags.contains(.maskCommand) { result.insert(.command) }
        return result
    }

    static func modifierFlags(from nsFlags: NSEvent.ModifierFlags) -> MumboPTTModifierFlags {
        var result: MumboPTTModifierFlags = []
        if nsFlags.contains(.control) { result.insert(.control) }
        if nsFlags.contains(.option) { result.insert(.option) }
        if nsFlags.contains(.shift) { result.insert(.shift) }
        if nsFlags.contains(.command) { result.insert(.command) }
        return result
    }

    static func isModifierDown(keyCode: Int, cgFlags: CGEventFlags) -> Bool {
        let raw = cgFlags.rawValue
        let hasSideBits = (raw & (
            nxDeviceLeftControl | nxDeviceRightControl |
            nxDeviceLeftShift | nxDeviceRightShift |
            nxDeviceLeftCommand | nxDeviceRightCommand |
            nxDeviceLeftOption | nxDeviceRightOption
        )) != 0

        switch keyCode {
        case 59: return hasSideBits ? (raw & nxDeviceLeftControl) != 0 : cgFlags.contains(.maskControl)
        case 62: return hasSideBits ? (raw & nxDeviceRightControl) != 0 : cgFlags.contains(.maskControl)
        case 56: return hasSideBits ? (raw & nxDeviceLeftShift) != 0 : cgFlags.contains(.maskShift)
        case 60: return hasSideBits ? (raw & nxDeviceRightShift) != 0 : cgFlags.contains(.maskShift)
        case 55: return hasSideBits ? (raw & nxDeviceLeftCommand) != 0 : cgFlags.contains(.maskCommand)
        case 54: return hasSideBits ? (raw & nxDeviceRightCommand) != 0 : cgFlags.contains(.maskCommand)
        case 58: return hasSideBits ? (raw & nxDeviceLeftOption) != 0 : cgFlags.contains(.maskAlternate)
        case 61: return hasSideBits ? (raw & nxDeviceRightOption) != 0 : cgFlags.contains(.maskAlternate)
        case 57: return cgFlags.contains(.maskAlphaShift)
        case 63: return cgFlags.contains(.maskSecondaryFn)
        default: return false
        }
    }

    static func inputEvent(type: CGEventType, event: CGEvent) -> MumboPTTInputEvent? {
        let flags = event.flags
        let modifiers = modifierFlags(from: flags)

        switch type {
        case .keyDown:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            return .keyDown(code: code, modifiers: modifiers, isAutoRepeat: isRepeat)
        case .keyUp:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            return .keyUp(code: code)
        case .flagsChanged:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let isDown = isModifierDown(keyCode: code, cgFlags: flags)
            return .modifierChanged(code: code, isDown: isDown, modifiers: modifiers)
        case .otherMouseDown:
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            return .mouseDown(button: button, modifiers: modifiers)
        case .otherMouseUp:
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            return .mouseUp(button: button)
        default:
            return nil
        }
    }

    static func inputEvent(from nsEvent: NSEvent) -> MumboPTTInputEvent? {
        let modifiers = modifierFlags(from: nsEvent.modifierFlags)
        let cgFlags = CGEventFlags(rawValue: UInt64(nsEvent.modifierFlags.rawValue))

        switch nsEvent.type {
        case .keyDown:
            return .keyDown(code: Int(nsEvent.keyCode), modifiers: modifiers, isAutoRepeat: nsEvent.isARepeat)
        case .keyUp:
            return .keyUp(code: Int(nsEvent.keyCode))
        case .flagsChanged:
            let code = Int(nsEvent.keyCode)
            let isDown = isModifierDown(keyCode: code, cgFlags: cgFlags)
            return .modifierChanged(code: code, isDown: isDown, modifiers: modifiers)
        case .otherMouseDown:
            return .mouseDown(button: nsEvent.buttonNumber, modifiers: modifiers)
        case .otherMouseUp:
            return .mouseUp(button: nsEvent.buttonNumber)
        default:
            return nil
        }
    }
}

/// Manages lifecycle of a macOS global `CGEventTap` (listen-only) with graceful automatic fallback
/// to `NSEvent.addLocalMonitorForEvents` when Input Monitoring permission is denied or unavailable.
///
/// Includes stuck-key failsafes for tap timeout/disable, system sleep, focus loss (local fallback),
/// binding changes, disabling, and teardown.
@MainActor
public final class MacOSGlobalPTTMonitorController: ObservableObject {
    @Published public private(set) var monitorMode: MumboPTTMonitorMode = .stopped
    @Published public private(set) var permissionStatus: MumboPTTPermissionStatus = .unknown

    private var router = MumboPTTEventRouter()
    private var onTransmitChanged: ((Bool) -> Void)?
    private var onStateChanged: ((MumboPTTMonitorMode, MumboPTTPermissionStatus) -> Void)?

    private final class ResourceBox {
        var eventTap: CFMachPort?
        var runLoopSource: CFRunLoopSource?
        var localMonitor: Any?
        var resignObserver: NSObjectProtocol?
        var becomeActiveObserver: NSObjectProtocol?
        var sleepObserver: NSObjectProtocol?

        func tearDown() {
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                runLoopSource = nil
            }
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                eventTap = nil
            }
            if let localMonitor {
                NSEvent.removeMonitor(localMonitor)
                self.localMonitor = nil
            }
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
                self.resignObserver = nil
            }
            if let becomeActiveObserver {
                NotificationCenter.default.removeObserver(becomeActiveObserver)
                self.becomeActiveObserver = nil
            }
            if let sleepObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
                self.sleepObserver = nil
            }
        }

        deinit {
            tearDown()
        }
    }

    private let resources = ResourceBox()
    private var isStarted = false

    public init() {}

    public func start(
        isEnabled: Bool,
        binding: MumboPTTBinding,
        onTransmitChanged: @escaping (Bool) -> Void,
        onStateChanged: ((MumboPTTMonitorMode, MumboPTTPermissionStatus) -> Void)? = nil
    ) {
        self.onTransmitChanged = onTransmitChanged
        self.onStateChanged = onStateChanged
        router.isEnabled = isEnabled
        router.binding = binding

        guard !isStarted else { return }
        isStarted = true
        installSystemObservers()
        activatePreferredMonitor()
    }

    public func update(isEnabled: Bool, binding: MumboPTTBinding) {
        let bindingChanged = router.binding != binding
        let disabled = router.isEnabled && !isEnabled
        if bindingChanged {
            forceRelease(reason: .bindingChanged)
        } else if disabled {
            forceRelease(reason: .monitorStopped)
        }
        router.binding = binding
        router.isEnabled = isEnabled
    }

    public func refreshPermissionAndRestart() {
        guard isStarted else { return }
        forceRelease(reason: .permissionLost)
        tearDownMonitorsOnly()
        activatePreferredMonitor()
    }

    public func stop() {
        guard isStarted || monitorMode != .stopped else { return }
        isStarted = false
        forceRelease(reason: .monitorStopped)
        resources.tearDown()
        updateState(mode: .stopped, permission: MacOSInputMonitoringPermissions.currentStatus())
    }

    public func forceRelease(reason: MumboPTTStuckKeyReason) {
        if router.forceRelease(reason: reason) {
            onTransmitChanged?(false)
        }
    }

    fileprivate func handleTapDisabled(reason: MumboPTTStuckKeyReason) {
        forceRelease(reason: reason)
        if let tap = resources.eventTap, isStarted {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    fileprivate func handleNormalizedEvent(_ event: MumboPTTInputEvent) {
        // Ignore regular key presses when a text field in Mumbo itself is focused.
        let textFocused = isLocalTextInputFocused()
        if let transition = router.handleEvent(event, isTextInputFocused: textFocused) {
            onTransmitChanged?(transition)
        }
    }

    private func activatePreferredMonitor() {
        let status = MacOSInputMonitoringPermissions.currentStatus()
        if status == .granted && installGlobalEventTap() {
            updateState(mode: .globalEventTap, permission: .granted)
            return
        }

        // Permission denied or tap creation failed -> gracefully fall back to local monitor.
        installLocalFallbackMonitor()
        updateState(mode: .localFallback, permission: status)
    }

    private func installGlobalEventTap() -> Bool {
        let eventTypes: [CGEventType] = [
            .keyDown,
            .keyUp,
            .flagsChanged,
            .otherMouseDown,
            .otherMouseUp
        ]
        var mask: CGEventMask = 0
        for type in eventTypes {
            mask |= (CGEventMask(1) << type.rawValue)
        }

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let controller = Unmanaged<MacOSGlobalPTTMonitorController>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        controller.handleTapDisabled(reason: .tapTimeout)
                    }
                } else {
                    DispatchQueue.main.async {
                        controller.handleTapDisabled(reason: .tapTimeout)
                    }
                }
                return Unmanaged.passUnretained(event)
            }

            if let normalized = MacOSPTTEventConverter.inputEvent(type: type, event: event) {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        controller.handleNormalizedEvent(normalized)
                    }
                } else {
                    DispatchQueue.main.async {
                        controller.handleNormalizedEvent(normalized)
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        resources.eventTap = tap
        resources.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func installLocalFallbackMonitor() {
        guard resources.localMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp]
        resources.localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            if let normalized = MacOSPTTEventConverter.inputEvent(from: event) {
                self.handleNormalizedEvent(normalized)
                let shouldConsume = event.type == .keyDown
                    && !self.isLocalTextInputFocused()
                    && self.router.isPressed
                    && self.router.binding.kind == .key
                    && Int(event.keyCode) == self.router.binding.code
                if shouldConsume {
                    return nil
                }
            }
            return event
        }
    }

    private func tearDownMonitorsOnly() {
        if let source = resources.runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            resources.runLoopSource = nil
        }
        if let tap = resources.eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            resources.eventTap = nil
        }
        if let localMonitor = resources.localMonitor {
            NSEvent.removeMonitor(localMonitor)
            resources.localMonitor = nil
        }
    }

    private func installSystemObservers() {
        if resources.resignObserver == nil {
            resources.resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // In local fallback mode we cannot receive keyUp while unfocused,
                    // so release immediately to prevent stuck-open mics.
                    if self.monitorMode == .localFallback {
                        self.forceRelease(reason: .focusLost)
                    }
                }
            }
        }

        if resources.becomeActiveObserver == nil {
            resources.becomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isStarted else { return }
                    // Auto-upgrade if user just granted Input Monitoring in System Settings.
                    if self.monitorMode == .localFallback,
                       MacOSInputMonitoringPermissions.currentStatus() == .granted {
                        self.refreshPermissionAndRestart()
                    }
                }
            }
        }

        if resources.sleepObserver == nil {
            resources.sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.forceRelease(reason: .systemSleep)
                }
            }
        }
    }

    private func updateState(mode: MumboPTTMonitorMode, permission: MumboPTTPermissionStatus) {
        monitorMode = mode
        permissionStatus = permission
        onStateChanged?(mode, permission)
    }

    private func isLocalTextInputFocused() -> Bool {
        guard NSApp.isActive, let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }
}

/// Global Push-to-Talk listener for macOS powered by `CGEventTap` (`.listenOnly`),
/// automatically falling back to `NSEvent.addLocalMonitorForEvents` when Input Monitoring
/// permission is denied or unavailable.
public struct PTTKeyboardMonitor: View {
    public let isEnabled: Bool
    public let binding: MumboPTTBinding
    public let onTransmitChanged: (Bool) -> Void
    public let onMonitorStateChanged: ((MumboPTTMonitorMode, MumboPTTPermissionStatus) -> Void)?

    @StateObject private var controller = MacOSGlobalPTTMonitorController()

    public init(
        isEnabled: Bool,
        hotkeyCode: UInt16 = 49,
        onTransmitChanged: @escaping (Bool) -> Void
    ) {
        self.isEnabled = isEnabled
        self.binding = MumboPTTBinding.fromLegacyKeyCode(Int(hotkeyCode))
        self.onTransmitChanged = onTransmitChanged
        self.onMonitorStateChanged = nil
    }

    public init(
        isEnabled: Bool,
        binding: MumboPTTBinding,
        onTransmitChanged: @escaping (Bool) -> Void,
        onMonitorStateChanged: ((MumboPTTMonitorMode, MumboPTTPermissionStatus) -> Void)? = nil
    ) {
        self.isEnabled = isEnabled
        self.binding = binding
        self.onTransmitChanged = onTransmitChanged
        self.onMonitorStateChanged = onMonitorStateChanged
    }

    public var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                controller.start(
                    isEnabled: isEnabled,
                    binding: binding,
                    onTransmitChanged: onTransmitChanged,
                    onStateChanged: onMonitorStateChanged
                )
            }
            .onDisappear {
                controller.stop()
            }
            .onChange(of: isEnabled) { _, enabled in
                controller.update(isEnabled: enabled, binding: binding)
            }
            .onChange(of: binding) { _, nextBinding in
                controller.update(isEnabled: isEnabled, binding: nextBinding)
            }
    }
}
#endif
