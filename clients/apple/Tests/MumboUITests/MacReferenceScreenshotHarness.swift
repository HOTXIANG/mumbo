#if os(macOS)
import AppKit
import Foundation
import SwiftUI

/// `NSWindow` subclass that accepts key and main window focus even when borderless.
final class FocusableReferenceWindow: NSWindow {
    private(set) var orderOutCallCount = 0

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func orderOut(_ sender: Any?) {
        orderOutCallCount += 1
        super.orderOut(sender)
    }
}

/// Non-interactive backdrop window ordered strictly behind a reference capture window
/// so translucent or Liquid Glass surfaces refract deterministic synthetic content.
final class ReferenceBackdropWindow: NSWindow {
    private(set) var lastOrderedRelativeTo: Int?
    private(set) var orderOutCallCount = 0

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place == .below {
            lastOrderedRelativeTo = otherWin
        }
        super.order(place, relativeTo: otherWin)
    }

    override func orderOut(_ sender: Any?) {
        orderOutCallCount += 1
        super.orderOut(sender)
    }
}

/// Errors thrown by `MacReferenceScreenshotHarness` (fail-closed, zero silent bitmap fallback).
enum MacReferenceCaptureError: Error, Equatable, LocalizedError {
    case windowFailedToGainFocus(
        windowNumber: Int,
        appIsActive: Bool,
        windowIsKey: Bool,
        timeoutSeconds: TimeInterval
    )
    case captureFailed(exitStatus: Int32, stderr: String, path: String)
    case captureOutputTooSmall(bytes: Int, minimumBytes: Int, path: String)

    var errorDescription: String? {
        switch self {
        case let .windowFailedToGainFocus(windowNumber, appIsActive, windowIsKey, timeoutSeconds):
            return "Reference window #\(windowNumber) failed to gain focus within \(timeoutSeconds)s (appIsActive=\(appIsActive), windowIsKey=\(windowIsKey))."
        case let .captureFailed(exitStatus, stderr, path):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "screencapture failed with exit status \(exitStatus) for \(path)."
            }
            return "screencapture failed with exit status \(exitStatus) for \(path): \(trimmed)"
        case let .captureOutputTooSmall(bytes, minimumBytes, path):
            return "screencapture produced only \(bytes) bytes (expected > \(minimumBytes)) at \(path)."
        }
    }
}

/// Deterministic non-PII backdrop rendered behind translucent reference capture windows.
enum SyntheticBackdropStyle: Equatable {
    case solid(red: Double, green: Double, blue: Double, alpha: Double = 1.0)
    case gradient
}

/// Options controlling window appearance, focus acquisition, backdrop, and output validation.
///
/// NOTE: Unit-test harness options only. Its default `.borderless` `styleMask` hosts detached
/// subviews for offline tests and MUST NOT be used to generate canonical `docs/ui-reference/`
/// baselines — use the real `MumboApp` capture mode via `scripts/capture-macos-ui-reference.sh`.
struct MacReferenceCaptureOptions {
    var size: NSSize
    var scheme: ColorScheme
    var styleMask: NSWindow.StyleMask
    var origin: NSPoint
    var focusTimeoutSeconds: TimeInterval
    var pollIntervalSeconds: TimeInterval
    var settleIterations: Int
    var allowUnfocusedState: Bool
    var syntheticBackdrop: SyntheticBackdropStyle?
    var backdropPadding: CGFloat
    var minimumPNGBytes: Int

    init(
        size: NSSize,
        scheme: ColorScheme,
        styleMask: NSWindow.StyleMask = [.borderless],
        origin: NSPoint = NSPoint(x: 120, y: 120),
        focusTimeoutSeconds: TimeInterval = 2.0,
        pollIntervalSeconds: TimeInterval = 0.05,
        settleIterations: Int = 6,
        allowUnfocusedState: Bool = false,
        syntheticBackdrop: SyntheticBackdropStyle? = nil,
        backdropPadding: CGFloat = 48,
        minimumPNGBytes: Int = 2048
    ) {
        self.size = size
        self.scheme = scheme
        self.styleMask = styleMask
        self.origin = origin
        self.focusTimeoutSeconds = focusTimeoutSeconds
        self.pollIntervalSeconds = pollIntervalSeconds
        self.settleIterations = settleIterations
        self.allowUnfocusedState = allowUnfocusedState
        self.syntheticBackdrop = syntheticBackdrop
        self.backdropPadding = backdropPadding
        self.minimumPNGBytes = minimumPNGBytes
    }
}

/// Injectable abstraction over AppKit app activation, window focus ordering, and run-loop waiting.
@MainActor
protocol FocusProbe: AnyObject {
    var isAppActive: Bool { get }
    var isWindowKey: Bool { get }
    var windowNumber: Int { get }
    func setRegularActivationPolicy()
    func activateIgnoringOtherApps()
    func makeKeyAndOrderFront()
    func makeMain()
    func waitStep(duration: TimeInterval)
}

/// Live AppKit focus probe driving `NSApp`, `NSWindow`, and AppKit event pumping.
@MainActor
final class LiveAppKitFocusProbe: FocusProbe {
    /// Injectable hooks enabling offline unit tests for launch idempotency and event pumping
    /// without mutating process-global `NSApp` state.
    struct Hooks {
        var isAppActive: () -> Bool
        var isWindowKey: () -> Bool
        var windowNumber: () -> Int
        var isAppRunning: () -> Bool
        var setRegularActivationPolicy: () -> Void
        var finishLaunching: () -> Void
        var activateIgnoringOtherApps: () -> Void
        var makeKeyAndOrderFront: () -> Void
        var makeMain: () -> Void
        var nextEvent: (_ until: Date?) -> NSEvent?
        var sendEvent: (NSEvent) -> Void
        var updateWindows: () -> Void
    }

    private static var didFinishLaunching = false

    private let hooks: Hooks
    private let hasFinishedLaunching: () -> Bool
    private let markFinishedLaunching: () -> Void

    init(window: NSWindow) {
        self.hooks = Hooks(
            isAppActive: { NSApp.isActive },
            isWindowKey: { window.isKeyWindow },
            windowNumber: { window.windowNumber },
            isAppRunning: { NSApp.isRunning },
            setRegularActivationPolicy: {
                if NSApp.activationPolicy() != .regular {
                    _ = NSApp.setActivationPolicy(.regular)
                }
            },
            finishLaunching: { NSApp.finishLaunching() },
            activateIgnoringOtherApps: { NSApp.activate(ignoringOtherApps: true) },
            makeKeyAndOrderFront: { window.makeKeyAndOrderFront(nil) },
            makeMain: { window.makeMain() },
            nextEvent: { until in
                NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true)
            },
            sendEvent: { event in NSApp.sendEvent(event) },
            updateWindows: { NSApp.updateWindows() }
        )
        self.hasFinishedLaunching = { Self.didFinishLaunching }
        self.markFinishedLaunching = { Self.didFinishLaunching = true }
    }

    init(
        hooks: Hooks,
        hasFinishedLaunching: @escaping () -> Bool,
        markFinishedLaunching: @escaping () -> Void
    ) {
        self.hooks = hooks
        self.hasFinishedLaunching = hasFinishedLaunching
        self.markFinishedLaunching = markFinishedLaunching
    }

    var isAppActive: Bool {
        hooks.isAppActive()
    }

    var isWindowKey: Bool {
        hooks.isWindowKey()
    }

    var windowNumber: Int {
        hooks.windowNumber()
    }

    func setRegularActivationPolicy() {
        hooks.setRegularActivationPolicy()
        if !hooks.isAppRunning() && !hasFinishedLaunching() {
            markFinishedLaunching()
            hooks.finishLaunching()
        }
    }

    func activateIgnoringOtherApps() {
        hooks.activateIgnoringOtherApps()
    }

    func makeKeyAndOrderFront() {
        hooks.makeKeyAndOrderFront()
    }

    func makeMain() {
        hooks.makeMain()
    }

    func waitStep(duration: TimeInterval) {
        let clamped = max(0, duration)
        let deadline = Date().addingTimeInterval(clamped)
        while true {
            while let event = hooks.nextEvent(nil) {
                hooks.sendEvent(event)
            }
            hooks.updateWindows()
            if deadline.timeIntervalSinceNow <= 0 {
                break
            }
            if let event = hooks.nextEvent(deadline) {
                hooks.sendEvent(event)
            } else {
                break
            }
        }
    }
}

/// Injectable abstraction over WindowServer window screenshot capture.
protocol CaptureBackend {
    func capture(windowNumber: Int, to destinationURL: URL, minimumBytes: Int) throws
}

/// Live WindowServer capture backend invoking `/usr/sbin/screencapture -x -o -l <windowNumber> <path>`.
/// Never falls back to offscreen bitmap rendering.
struct WindowServerScreencaptureBackend: CaptureBackend {
    var executableURL: URL
    var timeoutSeconds: TimeInterval

    init(
        executableURL: URL = URL(fileURLWithPath: "/usr/sbin/screencapture"),
        timeoutSeconds: TimeInterval = 15.0
    ) {
        self.executableURL = executableURL
        self.timeoutSeconds = timeoutSeconds
    }

    func capture(windowNumber: Int, to destinationURL: URL, minimumBytes: Int) throws {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["-x", "-o", "-l", String(windowNumber), destinationURL.path]

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            throw MacReferenceCaptureError.captureFailed(
                exitStatus: -1,
                stderr: error.localizedDescription,
                path: destinationURL.path
            )
        }

        let waitTimeout = DispatchTime.now() + max(0.1, timeoutSeconds)
        var stderrData = Data()
        let stderrDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            stderrDone.signal()
        }

        if exitSemaphore.wait(timeout: waitTimeout) == .timedOut {
            process.terminate()
            _ = exitSemaphore.wait(timeout: .now() + 1.0)
            _ = stderrDone.wait(timeout: .now() + 0.5)
            let stderrText = String(data: stderrData, encoding: .utf8) ?? ""
            let message = stderrText.isEmpty
                ? "screencapture timed out after \(timeoutSeconds)s"
                : "screencapture timed out after \(timeoutSeconds)s: \(stderrText)"
            throw MacReferenceCaptureError.captureFailed(
                exitStatus: -1,
                stderr: message,
                path: destinationURL.path
            )
        }

        _ = stderrDone.wait(timeout: .now() + 1.0)
        let stderrText = String(data: stderrData, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            throw MacReferenceCaptureError.captureFailed(
                exitStatus: process.terminationStatus,
                stderr: stderrText,
                path: destinationURL.path
            )
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let byteCount = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard byteCount > minimumBytes else {
            throw MacReferenceCaptureError.captureOutputTooSmall(
                bytes: byteCount,
                minimumBytes: minimumBytes,
                path: destinationURL.path
            )
        }
    }
}

/// Fail-closed macOS focused-window harness for **offline unit tests only**.
///
/// MUST NOT be used to generate canonical `docs/ui-reference/` baseline PNGs; canonical macOS
/// baselines must be captured from real `MumboApp` production scenes via
/// `scripts/capture-macos-ui-reference.sh` (`MUMBO_UI_REFERENCE_CAPTURE=1`).
@MainActor
final class MacReferenceScreenshotHarness {
    typealias FocusProbeFactory = @MainActor (FocusableReferenceWindow) -> any FocusProbe
    typealias CaptureWindowFactory = @MainActor (MacReferenceCaptureOptions) -> FocusableReferenceWindow
    typealias BackdropWindowFactory = @MainActor (NSRect, SyntheticBackdropStyle, ColorScheme) -> ReferenceBackdropWindow

    private let focusProbeFactory: FocusProbeFactory
    private let captureBackend: any CaptureBackend
    private let captureWindowFactory: CaptureWindowFactory
    private let backdropWindowFactory: BackdropWindowFactory

    init(
        focusProbeFactory: FocusProbeFactory? = nil,
        captureBackend: any CaptureBackend = WindowServerScreencaptureBackend(),
        captureWindowFactory: CaptureWindowFactory? = nil,
        backdropWindowFactory: BackdropWindowFactory? = nil
    ) {
        self.focusProbeFactory = focusProbeFactory ?? { LiveAppKitFocusProbe(window: $0) }
        self.captureBackend = captureBackend
        self.captureWindowFactory = captureWindowFactory ?? Self.makeDefaultCaptureWindow
        self.backdropWindowFactory = backdropWindowFactory ?? Self.makeDefaultBackdropWindow
    }

    static func makeDefaultCaptureWindow(options: MacReferenceCaptureOptions) -> FocusableReferenceWindow {
        FocusableReferenceWindow(
            contentRect: NSRect(origin: options.origin, size: options.size),
            styleMask: options.styleMask,
            backing: .buffered,
            defer: false
        )
    }

    static func makeDefaultBackdropWindow(
        frame: NSRect,
        style: SyntheticBackdropStyle,
        scheme: ColorScheme
    ) -> ReferenceBackdropWindow {
        let window = ReferenceBackdropWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)

        let backdropView = SyntheticBackdropView(style: style, scheme: scheme)
        backdropView.frame = NSRect(origin: .zero, size: frame.size)
        window.contentView = backdropView
        window.backgroundColor = style.fallbackNSColor(for: scheme)
        return window
    }

    static func defaultSurfaceColor(for scheme: ColorScheme) -> NSColor {
        scheme == .dark
            ? NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.12, alpha: 1.0)
            : NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)
    }

    func capture<V: View>(
        _ view: V,
        to destinationURL: URL,
        options: MacReferenceCaptureOptions
    ) throws {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let appearance = NSAppearance(named: options.scheme == .dark ? .darkAqua : .aqua)
        let usesBackdrop = options.syntheticBackdrop != nil
        let surfaceNSColor = Self.defaultSurfaceColor(for: options.scheme)

        let rootView: AnyView
        if usesBackdrop {
            rootView = AnyView(
                view
                    .frame(width: options.size.width, height: options.size.height)
                    .environment(\.colorScheme, options.scheme)
            )
        } else {
            let bgColor = options.scheme == .dark
                ? Color(red: 0.11, green: 0.11, blue: 0.12)
                : Color(red: 0.96, green: 0.96, blue: 0.97)
            rootView = AnyView(
                view
                    .frame(width: options.size.width, height: options.size.height)
                    .background(bgColor)
                    .environment(\.colorScheme, options.scheme)
            )
        }

        let hosting = NSHostingView(rootView: rootView)
        hosting.appearance = appearance

        let captureWindow = captureWindowFactory(options)
        captureWindow.isReleasedWhenClosed = false
        captureWindow.appearance = appearance
        if usesBackdrop {
            captureWindow.isOpaque = false
            captureWindow.backgroundColor = .clear
        } else {
            captureWindow.isOpaque = true
            captureWindow.backgroundColor = surfaceNSColor
        }
        captureWindow.contentView = hosting
        captureWindow.setContentSize(options.size)

        let backdropWindow: ReferenceBackdropWindow?
        if let backdropStyle = options.syntheticBackdrop {
            let pad = max(0, options.backdropPadding)
            let backdropFrame = captureWindow.frame.insetBy(dx: -pad, dy: -pad)
            backdropWindow = backdropWindowFactory(backdropFrame, backdropStyle, options.scheme)
        } else {
            backdropWindow = nil
        }

        defer {
            backdropWindow?.orderOut(nil)
            captureWindow.orderOut(nil)
        }

        let probe = focusProbeFactory(captureWindow)
        probe.setRegularActivationPolicy()
        probe.activateIgnoringOtherApps()
        probe.makeKeyAndOrderFront()
        probe.makeMain()

        if let backdropWindow {
            backdropWindow.order(.below, relativeTo: probe.windowNumber)
        }

        captureWindow.display()
        hosting.layoutSubtreeIfNeeded()

        let pollInterval = max(0.001, options.pollIntervalSeconds)
        let timeout = max(0, options.focusTimeoutSeconds)
        var elapsed: TimeInterval = 0

        while !(probe.isAppActive && probe.isWindowKey) && elapsed + 1e-9 < timeout {
            let step = min(pollInterval, timeout - elapsed)
            probe.waitStep(duration: step)
            elapsed += step
            hosting.layoutSubtreeIfNeeded()
            captureWindow.displayIfNeeded()
        }

        if !(probe.isAppActive && probe.isWindowKey) && !options.allowUnfocusedState {
            throw MacReferenceCaptureError.windowFailedToGainFocus(
                windowNumber: probe.windowNumber,
                appIsActive: probe.isAppActive,
                windowIsKey: probe.isWindowKey,
                timeoutSeconds: options.focusTimeoutSeconds
            )
        }

        captureWindow.display()
        hosting.layoutSubtreeIfNeeded()
        for _ in 0..<max(0, options.settleIterations) {
            probe.waitStep(duration: pollInterval)
            hosting.layoutSubtreeIfNeeded()
            captureWindow.displayIfNeeded()
        }

        if !options.allowUnfocusedState {
            let preCheck = MacReferenceFocusGate.evaluatePreCapture(
                appIsActive: probe.isAppActive,
                windowIsKey: probe.isWindowKey,
                windowNumber: probe.windowNumber,
                hasRetried: false
            )
            if case .retryOnce = preCheck {
                probe.activateIgnoringOtherApps()
                probe.makeKeyAndOrderFront()
                if captureWindow.canBecomeMain {
                    probe.makeMain()
                }
                var reacquireElapsed: TimeInterval = 0
                while !(probe.isAppActive && probe.isWindowKey) && reacquireElapsed + 1e-9 < timeout {
                    let step = min(pollInterval, timeout - reacquireElapsed)
                    probe.waitStep(duration: step)
                    reacquireElapsed += step
                    hosting.layoutSubtreeIfNeeded()
                    captureWindow.displayIfNeeded()
                }
            }
            let finalPreCheck = MacReferenceFocusGate.evaluatePreCapture(
                appIsActive: probe.isAppActive,
                windowIsKey: probe.isWindowKey,
                windowNumber: probe.windowNumber,
                hasRetried: true
            )
            if case .fail = finalPreCheck {
                throw MacReferenceCaptureError.windowFailedToGainFocus(
                    windowNumber: probe.windowNumber,
                    appIsActive: probe.isAppActive,
                    windowIsKey: probe.isWindowKey,
                    timeoutSeconds: options.focusTimeoutSeconds
                )
            }
        }

        try captureBackend.capture(
            windowNumber: probe.windowNumber,
            to: destinationURL,
            minimumBytes: options.minimumPNGBytes
        )

        if !options.allowUnfocusedState {
            let postCheck = MacReferenceFocusGate.evaluatePostCapture(
                appIsActive: probe.isAppActive,
                windowIsKey: probe.isWindowKey,
                windowNumber: probe.windowNumber
            )
            if case .fail = postCheck {
                try? FileManager.default.removeItem(at: destinationURL)
                throw MacReferenceCaptureError.windowFailedToGainFocus(
                    windowNumber: probe.windowNumber,
                    appIsActive: probe.isAppActive,
                    windowIsKey: probe.isWindowKey,
                    timeoutSeconds: options.focusTimeoutSeconds
                )
            }
        }
    }
}

enum MacReferenceFocusGateDecision: Equatable {
    case pass
    case retryOnce
    case fail(reason: String)
}

enum MacReferenceFocusGate {
    static func evaluatePreCapture(
        appIsActive: Bool,
        windowIsKey: Bool,
        windowNumber: Int,
        hasRetried: Bool
    ) -> MacReferenceFocusGateDecision {
        guard windowNumber > 0 else {
            return .fail(reason: "Invalid target windowNumber: \(windowNumber)")
        }
        if appIsActive && windowIsKey {
            return .pass
        }
        if !hasRetried {
            return .retryOnce
        }
        return .fail(reason: "Window lost focus before capture (appIsActive=\(appIsActive), windowIsKey=\(windowIsKey))")
    }

    static func evaluatePostCapture(
        appIsActive: Bool,
        windowIsKey: Bool,
        windowNumber: Int
    ) -> MacReferenceFocusGateDecision {
        guard windowNumber > 0 else {
            return .fail(reason: "Invalid target windowNumber: \(windowNumber)")
        }
        guard appIsActive && windowIsKey else {
            return .fail(reason: "Window lost focus during capture (appIsActive=\(appIsActive), windowIsKey=\(windowIsKey))")
        }
        return .pass
    }
}

struct MacReferenceWatchdogDiagnostics: Equatable {
    let timeoutSeconds: TimeInterval
    let elapsedSeconds: TimeInterval
    let didStartCapture: Bool
    let appIsActive: Bool
    let visibleWindows: [String]
}

final class MacReferenceCaptureWatchdog {
    private let lock = NSLock()
    private let timeoutSeconds: TimeInterval
    private let startedAt: Date
    private var isCancelled = false
    private var didFire = false
    private var didStartCapture = false
    private var appIsActive = false
    private var visibleWindows: [String] = []

    init(timeoutSeconds: TimeInterval, startedAt: Date = Date()) {
        self.timeoutSeconds = max(0.05, timeoutSeconds)
        self.startedAt = startedAt
    }

    func update(didStartCapture: Bool, appIsActive: Bool, visibleWindows: [String]) {
        lock.lock()
        self.didStartCapture = didStartCapture
        self.appIsActive = appIsActive
        self.visibleWindows = visibleWindows
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        lock.unlock()
    }

    func consumeFireIfExpired(now: Date = Date()) -> MacReferenceWatchdogDiagnostics? {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled, !didFire else { return nil }
        let elapsed = now.timeIntervalSince(startedAt)
        guard elapsed >= timeoutSeconds else { return nil }
        didFire = true
        return MacReferenceWatchdogDiagnostics(
            timeoutSeconds: timeoutSeconds,
            elapsedSeconds: elapsed,
            didStartCapture: didStartCapture,
            appIsActive: appIsActive,
            visibleWindows: visibleWindows
        )
    }
}

private extension SyntheticBackdropStyle {
    func fallbackNSColor(for scheme: ColorScheme) -> NSColor {
        switch self {
        case let .solid(red, green, blue, alpha):
            return NSColor(calibratedRed: red, green: green, blue: blue, alpha: alpha)
        case .gradient:
            return scheme == .dark
                ? NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.18, alpha: 1.0)
                : NSColor(calibratedRed: 0.85, green: 0.91, blue: 0.98, alpha: 1.0)
        }
    }
}

private final class SyntheticBackdropView: NSView {
    private let style: SyntheticBackdropStyle
    private let scheme: ColorScheme
    private let gradientLayer = CAGradientLayer()

    init(style: SyntheticBackdropStyle, scheme: ColorScheme) {
        self.style = style
        self.scheme = scheme
        super.init(frame: .zero)
        wantsLayer = true
        configureLayer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        gradientLayer.frame = bounds
    }

    private func configureLayer() {
        guard let rootLayer = layer else { return }
        switch style {
        case let .solid(red, green, blue, alpha):
            rootLayer.backgroundColor = NSColor(
                calibratedRed: red,
                green: green,
                blue: blue,
                alpha: alpha
            ).cgColor
        case .gradient:
            gradientLayer.startPoint = CGPoint(x: 0.0, y: 1.0)
            gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.0)
            if scheme == .dark {
                gradientLayer.colors = [
                    NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.20, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.16, green: 0.10, blue: 0.24, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.08, green: 0.19, blue: 0.22, alpha: 1.0).cgColor
                ]
            } else {
                gradientLayer.colors = [
                    NSColor(calibratedRed: 0.82, green: 0.90, blue: 0.99, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.92, green: 0.86, blue: 0.98, alpha: 1.0).cgColor,
                    NSColor(calibratedRed: 0.84, green: 0.96, blue: 0.92, alpha: 1.0).cgColor
                ]
            }
            gradientLayer.frame = bounds
            rootLayer.addSublayer(gradientLayer)
        }
    }
}
#endif
