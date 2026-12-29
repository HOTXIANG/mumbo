#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import XCTest

@MainActor
final class MacReferenceScreenshotHarnessTests: XCTestCase {
    private final class MockFocusProbe: FocusProbe {
        var events: [String] = []
        var windowNumber: Int
        var focusSequence: [(appActive: Bool, windowKey: Bool)]
        var currentIndex = 0
        var waitStepCount = 0

        init(
            windowNumber: Int = 42,
            focusSequence: [(appActive: Bool, windowKey: Bool)]
        ) {
            self.windowNumber = windowNumber
            self.focusSequence = focusSequence
        }

        private var currentState: (appActive: Bool, windowKey: Bool) {
            guard !focusSequence.isEmpty else { return (false, false) }
            return focusSequence[min(currentIndex, focusSequence.count - 1)]
        }

        var isAppActive: Bool { currentState.appActive }
        var isWindowKey: Bool { currentState.windowKey }

        func setRegularActivationPolicy() {
            events.append("setRegularActivationPolicy")
        }

        func activateIgnoringOtherApps() {
            events.append("activateIgnoringOtherApps")
        }

        func makeKeyAndOrderFront() {
            events.append("makeKeyAndOrderFront")
        }

        func makeMain() {
            events.append("makeMain")
        }

        func waitStep(duration: TimeInterval) {
            waitStepCount += 1
            if currentIndex + 1 < focusSequence.count {
                currentIndex += 1
            }
        }
    }

    private final class MockCaptureBackend: CaptureBackend {
        var callCount = 0
        var lastWindowNumber: Int?
        var lastDestinationURL: URL?
        var lastMinimumBytes: Int?
        var handler: ((Int, URL, Int) throws -> Void)?

        func capture(windowNumber: Int, to destinationURL: URL, minimumBytes: Int) throws {
            callCount += 1
            lastWindowNumber = windowNumber
            lastDestinationURL = destinationURL
            lastMinimumBytes = minimumBytes
            if let handler {
                try handler(windowNumber, destinationURL, minimumBytes)
            }
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-ref-harness-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    // 1. FocusableReferenceWindow accepts key and main focus for both borderless and titled windows.
    func testFocusableReferenceWindowCanBecomeKeyAndMain() {
        let borderless = FocusableReferenceWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(borderless.canBecomeKey)
        XCTAssertTrue(borderless.canBecomeMain)

        let titled = FocusableReferenceWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(titled.canBecomeKey)
        XCTAssertTrue(titled.canBecomeMain)
    }

    // 2. Focus acquisition activates app, orders window key/main, polls, and succeeds once focus arrives.
    func testFocusAcquisitionPollsUntilFocusedAndSucceeds() throws {
        let tempDir = try makeTempDir()
        let destURL = tempDir.appendingPathComponent("focused.png")

        let probe = MockFocusProbe(
            windowNumber: 77,
            focusSequence: [
                (false, false),
                (true, false),
                (true, true)
            ]
        )
        let backend = MockCaptureBackend()
        let harness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in probe },
            captureBackend: backend
        )

        let options = MacReferenceCaptureOptions(
            size: NSSize(width: 160, height: 100),
            scheme: .light,
            focusTimeoutSeconds: 0.25,
            pollIntervalSeconds: 0.05,
            settleIterations: 2
        )

        try harness.capture(Text("Hello"), to: destURL, options: options)

        XCTAssertEqual(
            probe.events,
            [
                "setRegularActivationPolicy",
                "activateIgnoringOtherApps",
                "makeKeyAndOrderFront",
                "makeMain"
            ]
        )
        XCTAssertEqual(probe.waitStepCount, 4) // 2 focus polls + 2 settle iterations
        XCTAssertEqual(backend.callCount, 1)
        XCTAssertEqual(backend.lastWindowNumber, 77)
        XCTAssertEqual(backend.lastDestinationURL, destURL)
        XCTAssertEqual(backend.lastMinimumBytes, 2048)
    }

    // 3. Focus timeout fails closed and never invokes CaptureBackend.
    func testFocusTimeoutThrowsAndSkipsCaptureWhenUnfocusedDisallowed() throws {
        let tempDir = try makeTempDir()
        let destURL = tempDir.appendingPathComponent("timeout.png")

        let probe = MockFocusProbe(
            windowNumber: 88,
            focusSequence: [(true, false)]
        )
        let backend = MockCaptureBackend()
        let harness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in probe },
            captureBackend: backend
        )

        let options = MacReferenceCaptureOptions(
            size: NSSize(width: 160, height: 100),
            scheme: .dark,
            focusTimeoutSeconds: 0.15,
            pollIntervalSeconds: 0.05,
            settleIterations: 2,
            allowUnfocusedState: false
        )

        XCTAssertThrowsError(try harness.capture(Text("Unfocused"), to: destURL, options: options)) { error in
            XCTAssertEqual(
                error as? MacReferenceCaptureError,
                .windowFailedToGainFocus(
                    windowNumber: 88,
                    appIsActive: true,
                    windowIsKey: false,
                    timeoutSeconds: 0.15
                )
            )
        }
        XCTAssertEqual(backend.callCount, 0)
        XCTAssertEqual(probe.waitStepCount, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.path))
    }

    // 4. Explicit allowUnfocusedState bypasses focus timeout and invokes CaptureBackend.
    func testAllowUnfocusedStateBypassesFocusFailure() throws {
        let tempDir = try makeTempDir()
        let destURL = tempDir.appendingPathComponent("unfocused-allowed.png")

        let probe = MockFocusProbe(
            windowNumber: 99,
            focusSequence: [(false, false)]
        )
        let backend = MockCaptureBackend()
        let harness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in probe },
            captureBackend: backend
        )

        let options = MacReferenceCaptureOptions(
            size: NSSize(width: 160, height: 100),
            scheme: .light,
            focusTimeoutSeconds: 0.10,
            pollIntervalSeconds: 0.05,
            settleIterations: 1,
            allowUnfocusedState: true
        )

        try harness.capture(Text("Allowed"), to: destURL, options: options)

        XCTAssertEqual(backend.callCount, 1)
        XCTAssertEqual(backend.lastWindowNumber, 99)
    }

    // 5. Capture errors and undersized outputs propagate immediately with zero silent cacheDisplay fallback.
    func testCaptureFailureAndUndersizedOutputNeverFallBackToBitmap() throws {
        let tempDir = try makeTempDir()

        // 5a. Non-zero exit error propagated from backend; destination file is not created.
        let failURL = tempDir.appendingPathComponent("failed.png")
        let failProbe = MockFocusProbe(windowNumber: 55, focusSequence: [(true, true)])
        let failBackend = MockCaptureBackend()
        let expectedError = MacReferenceCaptureError.captureFailed(
            exitStatus: 1,
            stderr: "could not create image from window",
            path: failURL.path
        )
        failBackend.handler = { _, _, _ in
            throw expectedError
        }
        let failHarness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in failProbe },
            captureBackend: failBackend
        )
        let options = MacReferenceCaptureOptions(
            size: NSSize(width: 160, height: 100),
            scheme: .light,
            settleIterations: 0
        )

        XCTAssertThrowsError(try failHarness.capture(Text("Fail"), to: failURL, options: options)) { error in
            XCTAssertEqual(error as? MacReferenceCaptureError, expectedError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: failURL.path))

        // 5b. Real WindowServerScreencaptureBackend rejects undersized output file (<= minimumPNGBytes)
        //     and does not silently overwrite it with a bitmap render.
        let smallURL = tempDir.appendingPathComponent("small.png")
        let fakeScriptURL = tempDir.appendingPathComponent("fake-screencapture.sh")
        let sentinelBytes = Data(repeating: 0x42, count: 64)
        let script = """
        #!/bin/sh
        DEST="$5"
        printf '%0.sB' $(seq 1 64) > "$DEST"
        exit 0
        """
        try Data(script.utf8).write(to: fakeScriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeScriptURL.path)

        let realBackend = WindowServerScreencaptureBackend(executableURL: fakeScriptURL, timeoutSeconds: 5.0)
        let smallProbe = MockFocusProbe(windowNumber: 66, focusSequence: [(true, true)])
        let smallHarness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in smallProbe },
            captureBackend: realBackend
        )

        XCTAssertThrowsError(try smallHarness.capture(Text("Small"), to: smallURL, options: options)) { error in
            XCTAssertEqual(
                error as? MacReferenceCaptureError,
                .captureOutputTooSmall(bytes: 64, minimumBytes: 2048, path: smallURL.path)
            )
        }
        let persisted = try Data(contentsOf: smallURL)
        XCTAssertEqual(persisted, sentinelBytes)

        // 5c. Real WindowServerScreencaptureBackend propagates non-zero exit status and stderr.
        let errURL = tempDir.appendingPathComponent("exit-err.png")
        let failScriptURL = tempDir.appendingPathComponent("fake-screencapture-fail.sh")
        let failScript = """
        #!/bin/sh
        echo "Screen Recording permission denied" >&2
        exit 1
        """
        try Data(failScript.utf8).write(to: failScriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failScriptURL.path)

        let failRealBackend = WindowServerScreencaptureBackend(executableURL: failScriptURL, timeoutSeconds: 5.0)
        let errProbe = MockFocusProbe(windowNumber: 67, focusSequence: [(true, true)])
        let errHarness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in errProbe },
            captureBackend: failRealBackend
        )

        XCTAssertThrowsError(try errHarness.capture(Text("Denied"), to: errURL, options: options)) { error in
            guard case let .captureFailed(exitStatus, stderr, path) = error as? MacReferenceCaptureError else {
                return XCTFail("Expected captureFailed, got \(error)")
            }
            XCTAssertEqual(exitStatus, 1)
            XCTAssertTrue(stderr.contains("Screen Recording permission denied"))
            XCTAssertEqual(path, errURL.path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: errURL.path))
    }

    // 6. Synthetic backdrop orders behind capture window and tears down both windows on success and failure.
    func testSyntheticBackdropOrderingAndTeardownOnSuccessAndFailure() throws {
        let tempDir = try makeTempDir()

        func runScenario(
            focusSequence: [(Bool, Bool)],
            backendError: MacReferenceCaptureError?,
            expectError: Bool
        ) throws {
            let destURL = tempDir.appendingPathComponent("backdrop-\(UUID().uuidString).png")
            var createdCaptureWindow: FocusableReferenceWindow?
            var createdBackdropWindow: ReferenceBackdropWindow?

            let probe = MockFocusProbe(windowNumber: 123, focusSequence: focusSequence)
            let backend = MockCaptureBackend()
            if let backendError {
                backend.handler = { _, _, _ in throw backendError }
            }

            let harness = MacReferenceScreenshotHarness(
                focusProbeFactory: { _ in probe },
                captureBackend: backend,
                captureWindowFactory: { options in
                    let window = MacReferenceScreenshotHarness.makeDefaultCaptureWindow(options: options)
                    createdCaptureWindow = window
                    return window
                },
                backdropWindowFactory: { frame, style, scheme in
                    let backdrop = MacReferenceScreenshotHarness.makeDefaultBackdropWindow(
                        frame: frame,
                        style: style,
                        scheme: scheme
                    )
                    createdBackdropWindow = backdrop
                    return backdrop
                }
            )

            let options = MacReferenceCaptureOptions(
                size: NSSize(width: 200, height: 140),
                scheme: .dark,
                focusTimeoutSeconds: 0.05,
                pollIntervalSeconds: 0.025,
                settleIterations: 0,
                syntheticBackdrop: .gradient,
                backdropPadding: 40
            )

            if expectError {
                XCTAssertThrowsError(try harness.capture(Text("Glass"), to: destURL, options: options))
            } else {
                try harness.capture(Text("Glass"), to: destURL, options: options)
            }

            let captureWindow = try XCTUnwrap(createdCaptureWindow)
            let backdropWindow = try XCTUnwrap(createdBackdropWindow)

            XCTAssertFalse(captureWindow.isOpaque)
            XCTAssertEqual(backdropWindow.lastOrderedRelativeTo, 123)
            XCTAssertEqual(backdropWindow.orderOutCallCount, 1)
            XCTAssertEqual(captureWindow.orderOutCallCount, 1)
            XCTAssertEqual(backdropWindow.frame.width, captureWindow.frame.width + 80, accuracy: 0.5)
            XCTAssertEqual(backdropWindow.frame.height, captureWindow.frame.height + 80, accuracy: 0.5)
        }

        // Success path
        try runScenario(focusSequence: [(true, true)], backendError: nil, expectError: false)
        // Focus timeout failure path
        try runScenario(focusSequence: [(false, false)], backendError: nil, expectError: true)
        // Capture backend failure path
        try runScenario(
            focusSequence: [(true, true)],
            backendError: .captureFailed(exitStatus: 1, stderr: "boom", path: "/tmp/x.png"),
            expectError: true
        )
    }

    // 7. LiveAppKitFocusProbe invokes finishLaunching once per process and before activation completes.
    func testLiveAppKitFocusProbeFinishLaunchingIsIdempotentAcrossCaptures() {
        var didFinish = false
        var calls: [String] = []
        var sawFlagSetInsideFinishLaunching = false

        func makeProbe() -> LiveAppKitFocusProbe {
            LiveAppKitFocusProbe(
                hooks: .init(
                    isAppActive: { false },
                    isWindowKey: { false },
                    windowNumber: { 101 },
                    isAppRunning: { false },
                    setRegularActivationPolicy: { calls.append("setRegularActivationPolicy") },
                    finishLaunching: {
                        sawFlagSetInsideFinishLaunching = didFinish
                        calls.append("finishLaunching")
                    },
                    activateIgnoringOtherApps: { calls.append("activateIgnoringOtherApps") },
                    makeKeyAndOrderFront: { calls.append("makeKeyAndOrderFront") },
                    makeMain: { calls.append("makeMain") },
                    nextEvent: { _ in nil },
                    sendEvent: { _ in },
                    updateWindows: { calls.append("updateWindows") }
                ),
                hasFinishedLaunching: { didFinish },
                markFinishedLaunching: { didFinish = true }
            )
        }

        let firstProbe = makeProbe()
        firstProbe.setRegularActivationPolicy()
        let secondProbe = makeProbe()
        secondProbe.setRegularActivationPolicy()

        XCTAssertTrue(didFinish)
        XCTAssertTrue(sawFlagSetInsideFinishLaunching)
        XCTAssertEqual(
            calls,
            [
                "setRegularActivationPolicy",
                "finishLaunching",
                "setRegularActivationPolicy"
            ]
        )
    }

    // 8. LiveAppKitFocusProbe skips finishLaunching when NSApp is already running.
    func testLiveAppKitFocusProbeSkipsFinishLaunchingWhenAppIsAlreadyRunning() {
        var didFinish = false
        var finishLaunchingCount = 0
        var setPolicyCount = 0

        let probe = LiveAppKitFocusProbe(
            hooks: .init(
                isAppActive: { true },
                isWindowKey: { true },
                windowNumber: { 102 },
                isAppRunning: { true },
                setRegularActivationPolicy: { setPolicyCount += 1 },
                finishLaunching: { finishLaunchingCount += 1 },
                activateIgnoringOtherApps: {},
                makeKeyAndOrderFront: {},
                makeMain: {},
                nextEvent: { _ in nil },
                sendEvent: { _ in },
                updateWindows: {}
            ),
            hasFinishedLaunching: { didFinish },
            markFinishedLaunching: { didFinish = true }
        )

        probe.setRegularActivationPolicy()

        XCTAssertEqual(setPolicyCount, 1)
        XCTAssertEqual(finishLaunchingCount, 0)
        XCTAssertFalse(didFinish)
    }

    // 9. LiveAppKitFocusProbe.waitStep drains pending AppKit events, waits for deadline events, and updates windows.
    func testLiveAppKitFocusProbeWaitStepPumpsAppKitEventsAndUpdatesWindows() throws {
        func makeEvent(_ subtype: Int16) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.otherEvent(
                    with: .applicationDefined,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 1,
                    context: nil,
                    subtype: subtype,
                    data1: 0,
                    data2: 0
                )
            )
        }

        let e1 = try makeEvent(1)
        let e2 = try makeEvent(2)
        let e3 = try makeEvent(3)

        var immediateQueue: [NSEvent] = [e1, e2]
        var deadlineQueue: [NSEvent] = [e3]
        var sentSubtypes: [Int16] = []
        var updateWindowsCount = 0
        var nonNilDeadlineCount = 0

        let probe = LiveAppKitFocusProbe(
            hooks: .init(
                isAppActive: { true },
                isWindowKey: { true },
                windowNumber: { 103 },
                isAppRunning: { false },
                setRegularActivationPolicy: {},
                finishLaunching: {},
                activateIgnoringOtherApps: {},
                makeKeyAndOrderFront: {},
                makeMain: {},
                nextEvent: { until in
                    if until == nil {
                        return immediateQueue.isEmpty ? nil : immediateQueue.removeFirst()
                    }
                    nonNilDeadlineCount += 1
                    return deadlineQueue.isEmpty ? nil : deadlineQueue.removeFirst()
                },
                sendEvent: { event in
                    sentSubtypes.append(event.subtype.rawValue)
                },
                updateWindows: {
                    updateWindowsCount += 1
                }
            ),
            hasFinishedLaunching: { true },
            markFinishedLaunching: {}
        )

        // Zero duration drains pending queue without waiting on a deadline.
        probe.waitStep(duration: 0)
        XCTAssertEqual(sentSubtypes, [1, 2])
        XCTAssertEqual(nonNilDeadlineCount, 0)
        XCTAssertEqual(updateWindowsCount, 1)

        // Positive duration delivers deadline events, then drains and updates windows until nil.
        sentSubtypes.removeAll()
        updateWindowsCount = 0
        probe.waitStep(duration: 0.05)
        XCTAssertEqual(sentSubtypes, [3])
        XCTAssertEqual(nonNilDeadlineCount, 2)
        XCTAssertEqual(updateWindowsCount, 2)
    }

    // 10. Pre/post focus gate decisions enforce active+key+valid windowNumber and single bounded retry.
    func testFocusGatePreAndPostCaptureDecisions() {
        XCTAssertEqual(
            MacReferenceFocusGate.evaluatePreCapture(appIsActive: true, windowIsKey: true, windowNumber: 12, hasRetried: false),
            .pass
        )
        XCTAssertEqual(
            MacReferenceFocusGate.evaluatePreCapture(appIsActive: false, windowIsKey: true, windowNumber: 12, hasRetried: false),
            .retryOnce
        )
        if case .fail = MacReferenceFocusGate.evaluatePreCapture(appIsActive: false, windowIsKey: true, windowNumber: 12, hasRetried: true) {
            // expected
        } else {
            XCTFail("Expected pre-capture gate to fail after retry when appIsActive is false.")
        }
        if case .fail = MacReferenceFocusGate.evaluatePreCapture(appIsActive: true, windowIsKey: false, windowNumber: 12, hasRetried: true) {
            // expected
        } else {
            XCTFail("Expected pre-capture gate to fail after retry when windowIsKey is false.")
        }
        if case .fail = MacReferenceFocusGate.evaluatePreCapture(appIsActive: true, windowIsKey: true, windowNumber: 0, hasRetried: false) {
            // expected
        } else {
            XCTFail("Expected pre-capture gate to fail immediately for invalid windowNumber.")
        }

        XCTAssertEqual(
            MacReferenceFocusGate.evaluatePostCapture(appIsActive: true, windowIsKey: true, windowNumber: 12),
            .pass
        )
        if case .fail = MacReferenceFocusGate.evaluatePostCapture(appIsActive: true, windowIsKey: false, windowNumber: 12) {
            // expected
        } else {
            XCTFail("Expected post-capture gate to fail when windowIsKey drops during capture.")
        }
        if case .fail = MacReferenceFocusGate.evaluatePostCapture(appIsActive: false, windowIsKey: true, windowNumber: 12) {
            // expected
        } else {
            XCTFail("Expected post-capture gate to fail when appIsActive drops during capture.")
        }
    }

    // 11. Post-settle focus drop retries once; post-capture focus drop deletes written PNG and throws.
    func testHarnessReacquiresFocusAfterSettleAndDeletesPNGOnPostCaptureDrop() throws {
        let tempDir = try makeTempDir()

        // 11a. Drops focus during settle, regains on bounded retry -> succeeds.
        let retryURL = tempDir.appendingPathComponent("retried.png")
        let retryProbe = MockFocusProbe(
            windowNumber: 201,
            focusSequence: [
                (true, true),   // initial focus check passes
                (false, false), // dropped during settle iteration 1
                (true, true)    // regained on bounded retry
            ]
        )
        let retryBackend = MockCaptureBackend()
        let retryHarness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in retryProbe },
            captureBackend: retryBackend
        )
        try retryHarness.capture(
            Text("Retry"),
            to: retryURL,
            options: MacReferenceCaptureOptions(
                size: NSSize(width: 160, height: 100),
                scheme: .light,
                focusTimeoutSeconds: 0.15,
                pollIntervalSeconds: 0.05,
                settleIterations: 1
            )
        )
        XCTAssertEqual(retryBackend.callCount, 1)
        XCTAssertEqual(
            retryProbe.events.filter { $0 == "activateIgnoringOtherApps" }.count,
            2
        )

        // 11b. Loses focus during capture -> deletes PNG and throws.
        let postDropURL = tempDir.appendingPathComponent("post-drop.png")
        let postDropProbe = MockFocusProbe(windowNumber: 202, focusSequence: [(true, true)])
        let postDropBackend = MockCaptureBackend()
        postDropBackend.handler = { _, url, _ in
            try Data(repeating: 0x1, count: 4096).write(to: url)
            postDropProbe.focusSequence = [(false, false)]
            postDropProbe.currentIndex = 0
        }
        let postDropHarness = MacReferenceScreenshotHarness(
            focusProbeFactory: { _ in postDropProbe },
            captureBackend: postDropBackend
        )
        XCTAssertThrowsError(
            try postDropHarness.capture(
                Text("PostDrop"),
                to: postDropURL,
                options: MacReferenceCaptureOptions(
                    size: NSSize(width: 160, height: 100),
                    scheme: .dark,
                    settleIterations: 0
                )
            )
        ) { error in
            XCTAssertEqual(
                error as? MacReferenceCaptureError,
                .windowFailedToGainFocus(
                    windowNumber: 202,
                    appIsActive: false,
                    windowIsKey: false,
                    timeoutSeconds: 2.0
                )
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: postDropURL.path))
    }

    // 12. Watchdog fires exactly once after timeout with diagnostics, and never after cancel().
    func testWatchdogTimeoutHelperLifecycle() {
        let start = Date(timeIntervalSince1970: 1_000)
        let watchdog = MacReferenceCaptureWatchdog(timeoutSeconds: 30.0, startedAt: start)
        watchdog.update(didStartCapture: false, appIsActive: true, visibleWindows: ["Mumbo#42"])

        XCTAssertNil(watchdog.consumeFireIfExpired(now: start.addingTimeInterval(29.9)))

        let fired = watchdog.consumeFireIfExpired(now: start.addingTimeInterval(30.5))
        XCTAssertEqual(
            fired,
            MacReferenceWatchdogDiagnostics(
                timeoutSeconds: 30.0,
                elapsedSeconds: 30.5,
                didStartCapture: false,
                appIsActive: true,
                visibleWindows: ["Mumbo#42"]
            )
        )
        XCTAssertNil(watchdog.consumeFireIfExpired(now: start.addingTimeInterval(60.0)))

        let cancelled = MacReferenceCaptureWatchdog(timeoutSeconds: 10.0, startedAt: start)
        cancelled.cancel()
        XCTAssertNil(cancelled.consumeFireIfExpired(now: start.addingTimeInterval(99.0)))
    }
}
#endif
