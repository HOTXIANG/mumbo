import SwiftUI
#if os(macOS)
import AppKit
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
/// In-app local-event monitor for macOS Push-to-Talk hotkey (defaults to Space, keyCode 49).
///
/// Uses `NSEvent.addLocalMonitorForEvents`, so it only fires while `MumboApp` has window focus
/// and does not capture keys globally when the app is backgrounded.
public struct PTTKeyboardMonitor: View {
    public let isEnabled: Bool
    public let hotkeyCode: UInt16
    public let onTransmitChanged: (Bool) -> Void

    @State private var isPressed = false
    @State private var keyDownMonitor: Any?
    @State private var keyUpMonitor: Any?
    @State private var resignObserver: NSObjectProtocol?

    public init(
        isEnabled: Bool,
        hotkeyCode: UInt16 = 49,
        onTransmitChanged: @escaping (Bool) -> Void
    ) {
        self.isEnabled = isEnabled
        self.hotkeyCode = hotkeyCode
        self.onTransmitChanged = onTransmitChanged
    }

    public var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                startMonitoring()
            }
            .onDisappear {
                stopMonitoring()
                stopTransmitting()
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    stopTransmitting()
                }
            }
            .onChange(of: hotkeyCode) { _, _ in
                stopTransmitting()
            }
    }

    private func startMonitoring() {
        guard keyDownMonitor == nil, keyUpMonitor == nil else { return }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isEnabled, !isTextInputFocused() else { return event }
            guard event.keyCode == hotkeyCode else { return event }
            if !isPressed {
                isPressed = true
                onTransmitChanged(true)
            }
            return nil
        }

        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in
            guard isEnabled else { return event }
            guard event.keyCode == hotkeyCode else { return event }
            if isPressed {
                isPressed = false
                onTransmitChanged(false)
            }
            return nil
        }

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                stopTransmitting()
            }
        }
    }

    private func stopMonitoring() {
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        if let keyUpMonitor {
            NSEvent.removeMonitor(keyUpMonitor)
            self.keyUpMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }

    private func stopTransmitting() {
        guard isPressed else { return }
        isPressed = false
        onTransmitChanged(false)
    }

    private func isTextInputFocused() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }
}
#endif
