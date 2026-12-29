#if os(macOS)
import Foundation
import MumboCore
import XCTest

final class QuickLookCaptureReadinessTests: XCTestCase {
    private struct RGBAImage {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        var bytes: [UInt8]

        init(width: Int, height: Int, fill: (UInt8, UInt8, UInt8, UInt8)) {
            self.width = width
            self.height = height
            self.bytesPerRow = width * 4
            var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
            for idx in stride(from: 0, to: buffer.count, by: 4) {
                buffer[idx] = fill.0
                buffer[idx + 1] = fill.1
                buffer[idx + 2] = fill.2
                buffer[idx + 3] = fill.3
            }
            self.bytes = buffer
        }

        mutating func setPixel(x: Int, y: Int, rgba: (UInt8, UInt8, UInt8, UInt8)) {
            guard x >= 0, x < width, y >= 0, y < height else { return }
            let offset = y * bytesPerRow + x * 4
            bytes[offset] = rgba.0
            bytes[offset + 1] = rgba.1
            bytes[offset + 2] = rgba.2
            bytes[offset + 3] = rgba.3
        }

        mutating func fillRect(x0: Int, y0: Int, x1: Int, y1: Int, rgba: (UInt8, UInt8, UInt8, UInt8)) {
            for y in max(0, y0)..<min(height, y1) {
                for x in max(0, x0)..<min(width, x1) {
                    setPixel(x: x, y: y, rgba: rgba)
                }
            }
        }
    }

    private func makeRenderedPanelImage(width: Int = 970, height: Int = 643, dark: Bool) -> RGBAImage {
        var img = RGBAImage(width: width, height: height, fill: dark ? (32, 32, 32, 255) : (104, 104, 104, 255))
        let contentStartY = Int(Double(height) * 0.06)
        let startColor: (Double, Double, Double) = dark ? (20, 31, 61) : (204, 230, 252)
        let endColor: (Double, Double, Double) = dark ? (46, 107, 184) : (89, 148, 235)
        let cx = Double(width) * 0.375
        let cy = Double(contentStartY) + Double(height - contentStartY) * 0.5
        let rx = Double(width) * 0.25
        let ry = Double(height - contentStartY) * 0.25

        for y in contentStartY..<height {
            let ty = Double(y - contentStartY) / Double(max(1, height - contentStartY - 1))
            for x in 0..<width {
                let tx = Double(x) / Double(max(1, width - 1))
                let t = 0.5 * (tx + ty)
                var r = startColor.0 + (endColor.0 - startColor.0) * t
                var g = startColor.1 + (endColor.1 - startColor.1) * t
                var b = startColor.2 + (endColor.2 - startColor.2) * t
                let dx = (Double(x) - cx) / rx
                let dy = (Double(y) - cy) / ry
                if dx * dx + dy * dy <= 1.0 {
                    r = r * 0.78 + 255.0 * 0.22
                    g = g * 0.78 + 255.0 * 0.22
                    b = b * 0.78 + 255.0 * 0.22
                }
                img.setPixel(
                    x: x,
                    y: y,
                    rgba: (
                        UInt8(max(0, min(255, r.rounded()))),
                        UInt8(max(0, min(255, g.rounded()))),
                        UInt8(max(0, min(255, b.rounded()))),
                        255
                    )
                )
            }
        }
        return img
    }

    private func addCentralSpinner(to img: inout RGBAImage, lightPanel: Bool) {
        let cx = img.width / 2
        let cy = img.height / 2
        let radius = min(img.width, img.height) / 30
        let bladeColor: (UInt8, UInt8, UInt8, UInt8) = lightPanel ? (15, 15, 15, 255) : (235, 235, 235, 255)
        img.fillRect(
            x0: cx - radius,
            y0: cy - radius,
            x1: cx + radius,
            y1: cy + radius,
            rgba: bladeColor
        )
    }

    func testRejectsBlankLightAndDarkPlaceholderPanels() {
        let blankLight = RGBAImage(width: 810, height: 543, fill: (104, 104, 104, 255))
        let lightResult = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: blankLight.bytes,
            width: blankLight.width,
            height: blankLight.height,
            bytesPerRow: blankLight.bytesPerRow
        )
        XCTAssertEqual(lightResult.reason, .flatOrSpinnerPanel)

        let blankDark = RGBAImage(width: 810, height: 543, fill: (32, 32, 32, 255))
        let darkResult = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: blankDark.bytes,
            width: blankDark.width,
            height: blankDark.height,
            bytesPerRow: blankDark.bytesPerRow
        )
        XCTAssertEqual(darkResult.reason, .flatOrSpinnerPanel)
    }

    func testRejectsFlatPanelWithHighContrastCentralSpinner() {
        var spinnerLight = RGBAImage(width: 810, height: 543, fill: (104, 104, 104, 255))
        addCentralSpinner(to: &spinnerLight, lightPanel: true)
        let lightResult = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: spinnerLight.bytes,
            width: spinnerLight.width,
            height: spinnerLight.height,
            bytesPerRow: spinnerLight.bytesPerRow
        )
        XCTAssertFalse(lightResult.isReady)
        XCTAssertEqual(lightResult.reason, .flatOrSpinnerPanel)

        var spinnerDark = RGBAImage(width: 810, height: 543, fill: (32, 32, 32, 255))
        addCentralSpinner(to: &spinnerDark, lightPanel: false)
        let darkResult = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: spinnerDark.bytes,
            width: spinnerDark.width,
            height: spinnerDark.height,
            bytesPerRow: spinnerDark.bytesPerRow
        )
        XCTAssertFalse(darkResult.isReady)
        XCTAssertEqual(darkResult.reason, .flatOrSpinnerPanel)
    }

    func testRejectsMidResizePartialFrameWithFlatDarkMargins() {
        // Mirrors the observed t=1.0s QuickLookUIService mid-resize frame: image painted in
        // the bottom-left portion while top and right strips remain flat (32, 32, 32).
        var partial = makeRenderedPanelImage(width: 970, height: 643, dark: false)
        partial.fillRect(x0: 0, y0: 0, x1: 970, y1: 140, rgba: (32, 32, 32, 255))
        partial.fillRect(x0: 800, y0: 0, x1: 970, y1: 643, rgba: (32, 32, 32, 255))

        let result = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: partial.bytes,
            width: partial.width,
            height: partial.height,
            bytesPerRow: partial.bytesPerRow
        )
        XCTAssertFalse(result.isReady)
        XCTAssertEqual(result.reason, .partialOrMarginPanel)
        XCTAssertGreaterThanOrEqual(result.metrics.flatAchromaticCornerCount, 2)
        XCTAssertGreaterThanOrEqual(result.metrics.flatAchromaticEdgeStripCount, 1)
    }

    func testRejectsInvalidOrTruncatedImageBuffer() {
        let tooSmall = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: [UInt8](repeating: 128, count: 32 * 32 * 4),
            width: 32,
            height: 32,
            bytesPerRow: 32 * 4
        )
        XCTAssertEqual(tooSmall.reason, .invalidImageBuffer)

        let truncated = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: [UInt8](repeating: 128, count: 100),
            width: 128,
            height: 128,
            bytesPerRow: 128 * 4
        )
        XCTAssertEqual(truncated.reason, .invalidImageBuffer)
    }

    func testAcceptsRenderedLightAndDarkSyntheticPreviews() {
        let light = makeRenderedPanelImage(dark: false)
        let lightResult = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: light.bytes,
            width: light.width,
            height: light.height,
            bytesPerRow: light.bytesPerRow
        )
        XCTAssertTrue(lightResult.isReady, "Expected Light rendered preview to pass: \(lightResult)")
        XCTAssertEqual(lightResult.metrics.flatAchromaticCornerCount, 0)
        XCTAssertEqual(lightResult.metrics.flatAchromaticEdgeStripCount, 0)

        let dark = makeRenderedPanelImage(dark: true)
        let darkResult = MumboQuickLookCaptureReadiness.evaluate(
            rgbaBytes: dark.bytes,
            width: dark.width,
            height: dark.height,
            bytesPerRow: dark.bytesPerRow
        )
        XCTAssertTrue(darkResult.isReady, "Expected Dark rendered preview to pass: \(darkResult)")
        XCTAssertEqual(darkResult.metrics.flatAchromaticCornerCount, 0)
        XCTAssertEqual(darkResult.metrics.flatAchromaticEdgeStripCount, 0)
    }

    func testPollerWaitsThroughSpinnerAndPartialThenConfirmsStableReadyFrame() async {
        let blankMetrics = MumboQuickLookReadinessMetrics(
            width: 810,
            height: 543,
            sampleCount: 384,
            nonCenterSampleCount: 336,
            uniqueQuantizedColors: 1,
            modeFraction: 1.0,
            maxChannelSpread: 0,
            flatAchromaticCornerCount: 4,
            maxCornerChannelDiff: 0,
            flatAchromaticEdgeStripCount: 0
        )
        let readyMetrics = MumboQuickLookReadinessMetrics(
            width: 970,
            height: 643,
            sampleCount: 384,
            nonCenterSampleCount: 336,
            uniqueQuantizedColors: 23,
            modeFraction: 0.07,
            maxChannelSpread: 85,
            flatAchromaticCornerCount: 0,
            maxCornerChannelDiff: 70,
            flatAchromaticEdgeStripCount: 0
        )
        let sequence: [MumboQuickLookPollAttempt] = [
            .init(evaluation: .notReady(reason: .flatOrSpinnerPanel, metrics: blankMetrics), frameWidth: 810, frameHeight: 543, bytes: 68_725),
            .init(evaluation: .notReady(reason: .partialOrMarginPanel, metrics: blankMetrics), frameWidth: 970, frameHeight: 643, bytes: 910_002),
            .init(evaluation: .ready(metrics: readyMetrics), frameWidth: 940, frameHeight: 620, bytes: 1_100_000),
            .init(evaluation: .ready(metrics: readyMetrics), frameWidth: 970, frameHeight: 643, bytes: 1_267_448),
            .init(evaluation: .ready(metrics: readyMetrics), frameWidth: 970, frameHeight: 643, bytes: 1_267_448)
        ]

        var clock = Date(timeIntervalSince1970: 1_000)
        var index = 0
        var sleepCount = 0

        let outcome = await MumboQuickLookReadinessPoller.waitUntilReady(
            maxWaitSeconds: 10.0,
            pollIntervalSeconds: 0.25,
            requireConfirmation: true,
            now: { clock },
            sleep: { interval in
                sleepCount += 1
                clock = clock.addingTimeInterval(interval)
            },
            attempt: {
                let item = sequence[min(index, sequence.count - 1)]
                index += 1
                return item
            }
        )

        XCTAssertEqual(sleepCount, 4)
        switch outcome {
        case let .ready(attempts, elapsed, evaluation, frameWidth, frameHeight, bytes):
            XCTAssertEqual(attempts, 5)
            XCTAssertEqual(elapsed, 1.0, accuracy: 0.001)
            XCTAssertTrue(evaluation.isReady)
            XCTAssertEqual(frameWidth, 970)
            XCTAssertEqual(frameHeight, 643)
            XCTAssertEqual(bytes, 1_267_448)
        case let .timedOut(attempts, _, _, _, _, _):
            XCTFail("Expected ready outcome, got timedOut after \(attempts) attempts.")
        }
    }

    func testPollerTimesOutWhenSpinnerNeverClears() async {
        let blankMetrics = MumboQuickLookReadinessMetrics(
            width: 810,
            height: 543,
            sampleCount: 384,
            nonCenterSampleCount: 336,
            uniqueQuantizedColors: 1,
            modeFraction: 1.0,
            maxChannelSpread: 0,
            flatAchromaticCornerCount: 4,
            maxCornerChannelDiff: 0,
            flatAchromaticEdgeStripCount: 0
        )

        var clock = Date(timeIntervalSince1970: 2_000)
        let outcome = await MumboQuickLookReadinessPoller.waitUntilReady(
            maxWaitSeconds: 0.5,
            pollIntervalSeconds: 0.25,
            requireConfirmation: true,
            now: { clock },
            sleep: { interval in
                clock = clock.addingTimeInterval(interval)
            },
            attempt: {
                .init(
                    evaluation: .notReady(reason: .flatOrSpinnerPanel, metrics: blankMetrics),
                    frameWidth: 810,
                    frameHeight: 543,
                    bytes: 63_460
                )
            }
        )

        switch outcome {
        case .ready:
            XCTFail("Expected timedOut when spinner never clears.")
        case let .timedOut(attempts, elapsed, lastEvaluation, frameWidth, frameHeight, bytes):
            XCTAssertEqual(attempts, 3)
            XCTAssertEqual(elapsed, 0.5, accuracy: 0.001)
            XCTAssertEqual(lastEvaluation.reason, .flatOrSpinnerPanel)
            XCTAssertEqual(frameWidth, 810)
            XCTAssertEqual(frameHeight, 543)
            XCTAssertEqual(bytes, 63_460)
        }
    }

    func testPollerTimesOutWhenSingleReadyFrameArrivesAtDeadlineWithoutConfirmation() async {
        let readyMetrics = MumboQuickLookReadinessMetrics(
            width: 970,
            height: 643,
            sampleCount: 384,
            nonCenterSampleCount: 336,
            uniqueQuantizedColors: 23,
            modeFraction: 0.07,
            maxChannelSpread: 85,
            flatAchromaticCornerCount: 0,
            maxCornerChannelDiff: 70,
            flatAchromaticEdgeStripCount: 0
        )
        let clock = Date(timeIntervalSince1970: 3_000)
        let outcome = await MumboQuickLookReadinessPoller.waitUntilReady(
            maxWaitSeconds: 0.0,
            pollIntervalSeconds: 0.25,
            requireConfirmation: true,
            now: { clock },
            sleep: { _ in },
            attempt: {
                .init(
                    evaluation: .ready(metrics: readyMetrics),
                    frameWidth: 970,
                    frameHeight: 643,
                    bytes: 1_267_448
                )
            }
        )
        if case .timedOut = outcome {
            // expected: confirmation never completed before deadline
        } else {
            XCTFail("Expected timedOut when unconfirmed ready frame arrives at deadline.")
        }
    }
}
#endif
