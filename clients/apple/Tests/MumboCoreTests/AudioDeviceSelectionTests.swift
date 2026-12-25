import Foundation
import XCTest
@testable import MumboCore

@MainActor
final class AudioDeviceSelectionTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "com.mumbo.audio-device-selection.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    func testSystemDefaultSentinelDetection() {
        XCTAssertTrue(MumboAudioDevice.isSystemDefaultSelection(nil))
        XCTAssertTrue(MumboAudioDevice.isSystemDefaultSelection(""))
        XCTAssertTrue(MumboAudioDevice.isSystemDefaultSelection(MumboAudioDevice.systemDefaultID))
        XCTAssertFalse(MumboAudioDevice.isSystemDefaultSelection("usb-mic-1"))
    }

    func testPickerSelectionIsNeverBlank() {
        let devices = [
            MumboAudioDevice(id: "macbook-mic", name: "MacBook Pro Microphone", isDefault: true, channelCount: 1),
            MumboAudioDevice(id: "usb-mic", name: "Studio USB Mic", isDefault: false, channelCount: 2)
        ]

        // Nil, empty, or sentinel map to System Default tag.
        XCTAssertEqual(
            MumboAudioDevice.pickerSelection(selectedID: nil, in: devices),
            MumboAudioDevice.systemDefaultID
        )
        XCTAssertEqual(
            MumboAudioDevice.pickerSelection(selectedID: "", in: devices),
            MumboAudioDevice.systemDefaultID
        )
        XCTAssertEqual(
            MumboAudioDevice.pickerSelection(selectedID: MumboAudioDevice.systemDefaultID, in: devices),
            MumboAudioDevice.systemDefaultID
        )

        // Present device stays selected.
        XCTAssertEqual(
            MumboAudioDevice.pickerSelection(selectedID: "usb-mic", in: devices),
            "usb-mic"
        )

        // Unplugged/stale saved device falls back to System Default tag.
        XCTAssertEqual(
            MumboAudioDevice.pickerSelection(selectedID: "unplugged-headset", in: devices),
            MumboAudioDevice.systemDefaultID
        )

        // Empty device list still resolves to System Default tag (never empty/blank).
        XCTAssertEqual(
            MumboAudioDevice.pickerSelection(selectedID: "usb-mic", in: []),
            MumboAudioDevice.systemDefaultID
        )
        XCTAssertEqual(
            MumboAudioDevice.pickerSelection(selectedID: nil, in: []),
            MumboAudioDevice.systemDefaultID
        )
    }

    func testSystemDefaultDisplayLabelIncludesActiveDefaultName() {
        XCTAssertEqual(MumboAudioDevice.systemDefaultDisplayLabel(devices: []), "System Default")

        let genericDefault = [
            MumboAudioDevice(id: "default", name: "Default", isDefault: true)
        ]
        XCTAssertEqual(
            MumboAudioDevice.systemDefaultDisplayLabel(devices: genericDefault),
            "System Default"
        )

        let concreteDefault = [
            MumboAudioDevice(id: "airpods-uid", name: "AirPods Pro", isDefault: true),
            MumboAudioDevice(id: "speakers-uid", name: "MacBook Pro Speakers", isDefault: false)
        ]
        XCTAssertEqual(
            MumboAudioDevice.systemDefaultDisplayLabel(devices: concreteDefault),
            "System Default (AirPods Pro)"
        )

        let noDefaultFlag = [
            MumboAudioDevice(id: "usb-1", name: "USB DAC", isDefault: false)
        ]
        XCTAssertEqual(
            MumboAudioDevice.systemDefaultDisplayLabel(devices: noDefaultFlag),
            "System Default"
        )
    }

    func testResolveEffectiveDeviceFollowsOSDefaultChanges() {
        let initialDevices = [
            MumboAudioDevice(id: "builtin", name: "MacBook Pro Microphone", isDefault: true),
            MumboAudioDevice(id: "usb", name: "Studio USB Mic", isDefault: false)
        ]
        XCTAssertEqual(
            MumboAudioDevice.resolveEffectiveDevice(selectedID: nil, in: initialDevices)?.id,
            "builtin"
        )

        // OS switches default route to AirPods.
        let updatedDevices = [
            MumboAudioDevice(id: "airpods", name: "AirPods Pro", isDefault: true),
            MumboAudioDevice(id: "builtin", name: "MacBook Pro Microphone", isDefault: false)
        ]
        XCTAssertEqual(
            MumboAudioDevice.resolveEffectiveDevice(selectedID: nil, in: updatedDevices)?.id,
            "airpods"
        )
        // Previously pinned USB mic was unplugged -> falls back to new OS default.
        XCTAssertNil(
            MumboAudioDevice.resolveSelectedDeviceID("usb", in: updatedDevices)
        )
        XCTAssertEqual(
            MumboAudioDevice.resolveEffectiveDevice(selectedID: "usb", in: updatedDevices)?.id,
            "airpods"
        )
    }

    func testStoreRefreshAndSystemDefaultSelection() async {
        let transport = MockVoiceTransport()
        transport.inputDevices = [
            MumboAudioDevice(id: "builtin-in", name: "Built-in Mic", isDefault: true, channelCount: 1),
            MumboAudioDevice(id: "usb-in", name: "USB Mic", isDefault: false, channelCount: 2)
        ]
        transport.outputDevices = [
            MumboAudioDevice(id: "builtin-out", name: "Built-in Speakers", isDefault: true),
            MumboAudioDevice(id: "hp-out", name: "Headphones", isDefault: false)
        ]

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        // Refresh populates devices even while disconnected from any voice channel.
        XCTAssertNil(store.activeChannelID)
        store.refreshAudioDevices()
        XCTAssertEqual(transport.refreshAudioDevicesCallCount, 1)
        XCTAssertEqual(store.inputDevices.count, 2)
        XCTAssertEqual(store.outputDevices.count, 2)

        // Selecting specific device pins it.
        await store.selectInputDevice(id: "usb-in")
        await store.selectOutputDevice(id: "hp-out")
        XCTAssertEqual(store.selectedInputDeviceID, "usb-in")
        XCTAssertEqual(store.selectedOutputDeviceID, "hp-out")

        // Selecting System Default clears pinned ID so transport follows OS default changes.
        await store.selectInputDevice(id: MumboAudioDevice.systemDefaultID)
        await store.selectOutputDevice(id: MumboAudioDevice.systemDefaultID)
        XCTAssertNil(store.selectedInputDeviceID)
        XCTAssertNil(store.selectedOutputDeviceID)

        // Re-pinning and then unplugging falls back to System Default on refresh.
        await store.selectInputDevice(id: "usb-in")
        await store.selectOutputDevice(id: "hp-out")
        transport.inputDevices = [
            MumboAudioDevice(id: "builtin-in", name: "Built-in Mic", isDefault: true, channelCount: 1)
        ]
        transport.outputDevices = [
            MumboAudioDevice(id: "builtin-out", name: "Built-in Speakers", isDefault: true)
        ]
        store.refreshAudioDevices()
        XCTAssertNil(store.selectedInputDeviceID)
        XCTAssertNil(store.selectedOutputDeviceID)
    }
}
