import Foundation

/// Platform-neutral semantic speaker labels corresponding to CoreAudio's
/// `AudioChannelLabel` values (`kAudioChannelLabel_Left`, `kAudioChannelLabel_Right`, etc.).
public enum MumboOutputChannelLabel: UInt32, Sendable, Equatable, Hashable {
    case unused = 0
    case left = 1
    case right = 2
    case center = 3
    case lfe = 4
    case leftSurround = 5
    case rightSurround = 6
    case rearSurroundLeft = 33
    case rearSurroundRight = 34
    case other = 0xFFFF_FFFE
    case unknown = 0xFFFF_FFFF

    /// Maps a raw CoreAudio `AudioChannelLabel` (`UInt32`) into a platform-neutral label.
    public static func fromCoreAudioLabel(_ rawLabel: UInt32) -> MumboOutputChannelLabel {
        switch rawLabel {
        case 0: return .unused
        case 1: return .left
        case 2: return .right
        case 3: return .center
        case 4: return .lfe
        case 5: return .leftSurround
        case 6: return .rightSurround
        case 33: return .rearSurroundLeft
        case 34: return .rearSurroundRight
        case 0xFFFF_FFFF: return .unknown
        default: return .other
        }
    }
}

/// Platform-neutral snapshot of an output device's speaker layout configuration
/// (e.g., from macOS Audio MIDI Setup).
public struct MumboOutputDeviceLayoutDescriptor: Sendable, Equatable {
    /// Total number of physical hardware output channels exposed by the device.
    public let hardwareOutputChannels: Int
    /// Semantic speaker label per 0-based hardware channel index (from
    /// `kAudioDevicePropertyPreferredChannelLayout`). `nil` when unavailable.
    public let preferredChannelLabels: [MumboOutputChannelLabel]?
    /// Fallback stereo pair from `kAudioDevicePropertyPreferredChannelsForStereo`
    /// using CoreAudio's 1-based channel indices (`(left1Based, right1Based)`).
    public let preferredStereoChannelsOneBased: (left: UInt32, right: UInt32)?

    public init(
        hardwareOutputChannels: Int,
        preferredChannelLabels: [MumboOutputChannelLabel]? = nil,
        preferredStereoChannelsOneBased: (left: UInt32, right: UInt32)? = nil
    ) {
        self.hardwareOutputChannels = hardwareOutputChannels
        self.preferredChannelLabels = preferredChannelLabels
        self.preferredStereoChannelsOneBased = preferredStereoChannelsOneBased
    }

    public static func == (
        lhs: MumboOutputDeviceLayoutDescriptor,
        rhs: MumboOutputDeviceLayoutDescriptor
    ) -> Bool {
        lhs.hardwareOutputChannels == rhs.hardwareOutputChannels
            && lhs.preferredChannelLabels == rhs.preferredChannelLabels
            && lhs.preferredStereoChannelsOneBased?.left == rhs.preferredStereoChannelsOneBased?.left
            && lhs.preferredStereoChannelsOneBased?.right == rhs.preferredStereoChannelsOneBased?.right
    }
}

/// Resolved 0-based physical output channel indices for stereo Left and Right speakers.
public struct MumboResolvedStereoPair: Sendable, Equatable {
    public let leftIndex: Int
    public let rightIndex: Int

    public init(leftIndex: Int, rightIndex: Int) {
        self.leftIndex = leftIndex
        self.rightIndex = rightIndex
    }
}

/// Pure, zero-AppKit/CoreAudio/LiveKit planner that maps rendered input channels to the
/// OS-configured speaker channels of the selected or default output device.
///
/// - Returns `nil` for standard 2-channel `(0, 1)` devices so CoreAudio's native default
///   mapping is preserved (and any prior custom channel map can be reset).
/// - For non-standard layouts or multi-channel hardware (`hardwareOutputChannels > 2` or
///   stereo pair not equal to `(0, 1)`), returns `[Int32]` of length `hardwareOutputChannels`
///   initialized to `-1` (silent on unused outputs), mapping stereo input as `(0, 1)` or mono
///   input centered as `(0, 0)` strictly to the OS-defined Left and Right indices.
/// - Never introduces hardcoded absolute hardware `[0, 1]` routing overrides.
public enum MumboOutputChannelMapPlanner {
    /// Resolves 0-based `(leftIndex, rightIndex)` speaker indices from semantic
    /// `preferredChannelLabels` first, falling back to 1-based `preferredStereoChannelsOneBased`.
    /// Returns `nil` when metadata is missing, incomplete, duplicate, or out of bounds.
    public static func resolveStereoPair(
        for descriptor: MumboOutputDeviceLayoutDescriptor
    ) -> MumboResolvedStereoPair? {
        let hwCount = descriptor.hardwareOutputChannels
        guard hwCount >= 2 else { return nil }

        // 1. Prefer semantic speaker labels from PreferredChannelLayout.
        if let labels = descriptor.preferredChannelLabels, !labels.isEmpty {
            let maxInspectCount = min(labels.count, hwCount)
            var leftIndex: Int?
            var rightIndex: Int?
            for index in 0..<maxInspectCount {
                switch labels[index] {
                case .left where leftIndex == nil:
                    leftIndex = index
                case .right where rightIndex == nil:
                    rightIndex = index
                default:
                    break
                }
            }
            if let left = leftIndex, let right = rightIndex, left != right {
                return MumboResolvedStereoPair(leftIndex: left, rightIndex: right)
            }
        }

        // 2. Fallback to 1-based PreferredChannelsForStereo.
        if let stereo = descriptor.preferredStereoChannelsOneBased {
            guard stereo.left >= 1, stereo.right >= 1 else { return nil }
            guard let leftOneBased = Int(exactly: stereo.left),
                  let rightOneBased = Int(exactly: stereo.right) else {
                return nil
            }
            let leftIndex = leftOneBased - 1
            let rightIndex = rightOneBased - 1
            guard leftIndex >= 0, leftIndex < hwCount,
                  rightIndex >= 0, rightIndex < hwCount,
                  leftIndex != rightIndex else {
                return nil
            }
            return MumboResolvedStereoPair(leftIndex: leftIndex, rightIndex: rightIndex)
        }

        return nil
    }

    /// Computes the `kAudioOutputUnitProperty_ChannelMap` array (`[Int32]`) for the given
    /// output device layout and source channel count (`1` for mono, `>= 2` for stereo).
    ///
    /// Returns `nil` when CoreAudio's native default routing should be preserved (standard
    /// 2-channel `(0, 1)` layout, `< 2` hardware channels, `< 1` input channels, or invalid/missing metadata).
    public static func planChannelMap(
        layout: MumboOutputDeviceLayoutDescriptor,
        inputChannelCount: Int
    ) -> [Int32]? {
        let hwCount = layout.hardwareOutputChannels
        guard hwCount >= 2, inputChannelCount >= 1 else { return nil }
        guard let pair = resolveStereoPair(for: layout) else { return nil }

        // Standard 2-channel (0, 1) devices keep CoreAudio's native default routing.
        if hwCount == 2 && pair.leftIndex == 0 && pair.rightIndex == 1 {
            return nil
        }

        var map = Array(repeating: Int32(-1), count: hwCount)
        let leftSource: Int32 = 0
        let rightSource: Int32 = inputChannelCount >= 2 ? 1 : 0
        map[pair.leftIndex] = leftSource
        map[pair.rightIndex] = rightSource
        return map
    }
}
