import Foundation

/// Visual presentation mode for chat messages based on standalone emoji grapheme count.
public enum EmojiOnlyDisplayMode: Equatable, Sendable {
    /// Standard chat bubble presentation (0, >= 4 emoji, mixed content, or ineligible message state).
    case standard
    /// Exactly 1 valid emoji grapheme cluster rendered bubbleless at 56 pt.
    case singleLarge
    /// 2 to 3 valid emoji grapheme clusters rendered bubbleless at 40 pt.
    case multiMedium
}

/// Pure, zero-dependency classifier determining whether a chat message renders as
/// large/medium bubbleless emoji following Apple iMessage parity rules.
///
/// Swift's `Unicode.Scalar.Properties.isEmoji` is `true` for ASCII digits `0`–`9`, `#`, and `*`,
/// so general clusters must explicitly exhibit emoji presentation (`isEmojiPresentation` or
/// VS16 `U+FE0F`) or match an explicit keycap / regional-indicator-pair / tag-flag sequence.
public enum EmojiOnlyMessageClassifier {
    private static let vs15Value: UInt32 = 0xFE0E
    private static let vs16Value: UInt32 = 0xFE0F
    private static let zwjValue: UInt32 = 0x200D
    private static let combiningEnclosingKeycapValue: UInt32 = 0x20E3
    private static let regionalIndicatorRange: ClosedRange<UInt32> = 0x1F1E6...0x1F1FF
    private static let tagFlagStartValue: UInt32 = 0x1F3F4
    private static let tagMiddleRange: ClosedRange<UInt32> = 0xE0020...0xE007E
    private static let tagFlagEndValue: UInt32 = 0xE007F

    /// Classifies raw message text into `.singleLarge` (1 emoji), `.multiMedium` (2–3 emoji),
    /// or `.standard` (empty, whitespace-only, >= 4 emoji, or containing any non-emoji content).
    public static func classify(text: String) -> EmojiOnlyDisplayMode {
        var emojiClusterCount = 0

        for character in text {
            if isWhitespaceCluster(character) {
                continue
            }
            guard isValidEmojiCluster(character) else {
                return .standard
            }
            emojiClusterCount += 1
            if emojiClusterCount >= 4 {
                return .standard
            }
        }

        switch emojiClusterCount {
        case 1:
            return .singleLarge
        case 2...3:
            return .multiMedium
        default:
            return .standard
        }
    }

    /// Classifies a chat message after applying bubbleless eligibility gates.
    ///
    /// Eligible identically for Channel Chat (`.channel`) and 1:1 Direct Messages
    /// (`.directMessage`), strictly requiring:
    /// `kind != .systemEvent && !isDeleted && attachmentIDs.isEmpty && deliveryState != .failed`.
    public static func classify(message: MumboChatMessage) -> EmojiOnlyDisplayMode {
        guard message.kind != .systemEvent,
              !message.isDeleted,
              message.attachmentIDs.isEmpty,
              message.deliveryState != .failed else {
            return .standard
        }
        return classify(text: message.body)
    }

    /// Strips outer and inter-emoji Unicode whitespace for clean bubbleless layout.
    /// Never mutates stored `message.body` (context-menu `Copy` always copies raw `message.body`).
    public static func normalizedDisplayText(for text: String) -> String {
        var result = String()
        result.reserveCapacity(text.utf8.count)
        for character in text where !isWhitespaceCluster(character) {
            result.append(character)
        }
        return result
    }

    private static func isWhitespaceCluster(_ character: Character) -> Bool {
        if character.isWhitespace {
            return true
        }
        let scalars = character.unicodeScalars
        return !scalars.isEmpty && scalars.allSatisfy { $0.properties.isWhitespace }
    }

    private static func isKeycapBase(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return (0x30...0x39).contains(value) || value == 0x23 || value == 0x2A
    }

    private static func isRegionalIndicator(_ scalar: Unicode.Scalar) -> Bool {
        regionalIndicatorRange.contains(scalar.value)
    }

    private static func isValidEmojiCluster(_ character: Character) -> Bool {
        let scalars = Array(character.unicodeScalars)
        guard !scalars.isEmpty else {
            return false
        }

        // VS15 forces text presentation and disqualifies the cluster.
        if scalars.contains(where: { $0.value == vs15Value }) {
            return false
        }

        // Keycap sequence: [0-9#*] + optional U+FE0F + U+20E3 (length 2 or 3).
        if scalars.count == 2,
           isKeycapBase(scalars[0]),
           scalars[1].value == combiningEnclosingKeycapValue {
            return true
        }
        if scalars.count == 3,
           isKeycapBase(scalars[0]),
           scalars[1].value == vs16Value,
           scalars[2].value == combiningEnclosingKeycapValue {
            return true
        }

        // Regional indicator flag pair: exactly 2 scalars in U+1F1E6...U+1F1FF.
        if scalars.contains(where: isRegionalIndicator) {
            return scalars.count == 2
                && isRegionalIndicator(scalars[0])
                && isRegionalIndicator(scalars[1])
        }

        // Tag sequence flag: U+1F3F4 + one or more U+E0020...U+E007E + U+E007F.
        if scalars.count >= 3,
           scalars.first?.value == tagFlagStartValue,
           scalars.last?.value == tagFlagEndValue,
           scalars.dropFirst().dropLast().allSatisfy({ tagMiddleRange.contains($0.value) }) {
            return true
        }

        // General emoji cluster: require at least one emoji-presentation scalar or VS16,
        // at least one actual emoji scalar (rejecting lone VS16/ZWJ), and every scalar
        // must belong to the valid emoji component set.
        var hasEmojiPresentationOrVS16 = false
        var hasEmojiScalar = false

        for scalar in scalars {
            let props = scalar.properties
            let value = scalar.value
            let isComponent = props.isEmoji
                || props.isEmojiPresentation
                || props.isEmojiModifier
                || value == zwjValue
                || value == vs16Value
            guard isComponent else {
                return false
            }
            if props.isEmojiPresentation || value == vs16Value {
                hasEmojiPresentationOrVS16 = true
            }
            if props.isEmoji || props.isEmojiPresentation {
                hasEmojiScalar = true
            }
        }

        return hasEmojiPresentationOrVS16 && hasEmojiScalar
    }
}
