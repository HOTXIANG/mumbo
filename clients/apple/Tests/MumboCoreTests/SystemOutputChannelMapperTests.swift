import Foundation
import Testing
@testable import MumboCore

@Suite("System output channel map planner")
struct SystemOutputChannelMapperTests {
    @Test("Standard 2-channel (0, 1) returns nil to preserve CoreAudio default routing")
    func standardTwoChannelReturnsNil() {
        let semanticLayout = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 2,
            preferredChannelLabels: [.left, .right],
            preferredStereoChannelsOneBased: (left: 1, right: 2)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: semanticLayout, inputChannelCount: 2) == nil)
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: semanticLayout, inputChannelCount: 1) == nil)

        let stereoOnlyLayout = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 2,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: (left: 1, right: 2)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: stereoOnlyLayout, inputChannelCount: 2) == nil)
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: stereoOnlyLayout, inputChannelCount: 1) == nil)
    }

    @Test("8-channel stereo routed to OS channels (3, 4) maps to 0-based (2, 3) and silences others")
    func eightChannelStereoPair3And4() {
        let layout = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: (left: 3, right: 4)
        )
        let map = MumboOutputChannelMapPlanner.planChannelMap(layout: layout, inputChannelCount: 2)
        #expect(map == [-1, -1, 0, 1, -1, -1, -1, -1])
    }

    @Test("8-channel mono routed to OS channels (7, 8) centers as (0, 0)")
    func eightChannelMonoPair7And8() {
        let layout = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: (left: 7, right: 8)
        )
        let map = MumboOutputChannelMapPlanner.planChannelMap(layout: layout, inputChannelCount: 1)
        #expect(map == [-1, -1, -1, -1, -1, -1, 0, 0])
    }

    @Test("5.1 and 7.1 semantic L/R layouts follow Left/Right labels and mute unused channels")
    func surroundSemanticLayouts() {
        let layout51 = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 6,
            preferredChannelLabels: [.left, .right, .center, .lfe, .leftSurround, .rightSurround],
            preferredStereoChannelsOneBased: nil
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: layout51, inputChannelCount: 2) == [0, 1, -1, -1, -1, -1])
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: layout51, inputChannelCount: 1) == [0, 0, -1, -1, -1, -1])

        // Real-world multi-channel surround ordering where Center/LFE precede Left/Right.
        let layout71Remapped = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: [
                .center,
                .lfe,
                .left,
                .right,
                .leftSurround,
                .rightSurround,
                .rearSurroundLeft,
                .rearSurroundRight
            ],
            preferredStereoChannelsOneBased: nil
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: layout71Remapped, inputChannelCount: 2) == [-1, -1, 0, 1, -1, -1, -1, -1])
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: layout71Remapped, inputChannelCount: 1) == [-1, -1, 0, 0, -1, -1, -1, -1])
    }

    @Test("Semantic labels take priority over PreferredChannelsForStereo and fall back when incomplete")
    func semanticPriorityAndFallback() {
        let semanticWins = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: [.unknown, .unknown, .unknown, .unknown, .left, .right, .unknown, .unknown],
            preferredStereoChannelsOneBased: (left: 1, right: 2)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: semanticWins, inputChannelCount: 2) == [-1, -1, -1, -1, 0, 1, -1, -1])

        let incompleteLabelsFallback = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: [.left, .unknown, .center, .lfe, .unknown, .unknown, .unknown, .unknown],
            preferredStereoChannelsOneBased: (left: 5, right: 6)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: incompleteLabelsFallback, inputChannelCount: 2) == [-1, -1, -1, -1, 0, 1, -1, -1])

        let emptyLabelsFallback = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 6,
            preferredChannelLabels: [],
            preferredStereoChannelsOneBased: (left: 3, right: 4)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: emptyLabelsFallback, inputChannelCount: 2) == [-1, -1, 0, 1, -1, -1])
    }

    @Test("Invalid, out-of-bounds, duplicate, or missing metadata safely falls back to nil")
    func invalidAndOutOfBoundsFallback() {
        // Zero in 1-based preferred stereo.
        let zeroIndex = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: (left: 0, right: 1)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: zeroIndex, inputChannelCount: 2) == nil)

        // Out-of-bounds 1-based channel index.
        let outOfBounds = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: (left: 7, right: 9)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: outOfBounds, inputChannelCount: 2) == nil)

        // Duplicate L/R channel index.
        let duplicatePair = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: (left: 3, right: 3)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: duplicatePair, inputChannelCount: 2) == nil)

        // Missing all layout metadata on multi-channel device (no hardcoded [0, 1] override).
        let missingMetadata = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: nil
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: missingMetadata, inputChannelCount: 2) == nil)

        // Labels outside hardware output channel count.
        let outOfBoundsLabel = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 2,
            preferredChannelLabels: [.unknown, .unknown, .left, .right],
            preferredStereoChannelsOneBased: nil
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: outOfBoundsLabel, inputChannelCount: 2) == nil)

        // Hardware channel count < 2 and input channel count < 1.
        let monoHardware = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 1,
            preferredChannelLabels: [.left],
            preferredStereoChannelsOneBased: (left: 1, right: 1)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: monoHardware, inputChannelCount: 2) == nil)

        let validEightCh = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: nil,
            preferredStereoChannelsOneBased: (left: 3, right: 4)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: validEightCh, inputChannelCount: 0) == nil)
    }

    @Test("Switching from multi-channel device back to standard 2-channel returns nil")
    func switchingBackToStandardTwoChannel() {
        let multiChannel = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 8,
            preferredChannelLabels: [.center, .lfe, .left, .right, .leftSurround, .rightSurround, .unknown, .unknown],
            preferredStereoChannelsOneBased: (left: 3, right: 4)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: multiChannel, inputChannelCount: 2) == [-1, -1, 0, 1, -1, -1, -1, -1])

        let standardTwoCh = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 2,
            preferredChannelLabels: [.left, .right],
            preferredStereoChannelsOneBased: (left: 1, right: 2)
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: standardTwoCh, inputChannelCount: 2) == nil)
    }

    @Test("Swapped 2-channel layout and raw CoreAudio label decoding work as expected")
    func swappedTwoChannelAndLabelDecoding() {
        let swapped = MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: 2,
            preferredChannelLabels: [.right, .left],
            preferredStereoChannelsOneBased: nil
        )
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: swapped, inputChannelCount: 2) == [1, 0])
        #expect(MumboOutputChannelMapPlanner.planChannelMap(layout: swapped, inputChannelCount: 1) == [0, 0])

        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(0) == .unused)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(1) == .left)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(2) == .right)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(3) == .center)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(4) == .lfe)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(5) == .leftSurround)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(6) == .rightSurround)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(33) == .rearSurroundLeft)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(34) == .rearSurroundRight)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(0xFFFF_FFFF) == .unknown)
        #expect(MumboOutputChannelLabel.fromCoreAudioLabel(99) == .other)
    }
}
