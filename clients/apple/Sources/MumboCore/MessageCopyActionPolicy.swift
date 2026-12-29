import Foundation

/// Deterministic copy action for a chat message bubble context menu.
public enum MumboMessageCopyAction: Equatable, Sendable {
    case none
    case copyFullMessage(String)
    case copySelectedText(String)

    /// The exact text payload to place on the system pasteboard, or `nil` when copying is unavailable.
    public var payload: String? {
        switch self {
        case .none:
            return nil
        case let .copyFullMessage(text), let .copySelectedText(text):
            return text
        }
    }

    /// Canonical localization key in `Localizable.xcstrings`, or `nil` when copying is unavailable.
    public var localizationKey: String? {
        switch self {
        case .none:
            return nil
        case .copyFullMessage:
            return "Copy"
        case .copySelectedText:
            return "Copy Selected Text"
        }
    }

    /// Resolves whether a bubble context menu displays `Copy Selected Text`, `Copy`, or no copy item.
    ///
    /// - Parameters:
    ///   - isSystemEvent: `true` for non-copyable system events.
    ///   - isDeleted: `true` for deleted message tombstones.
    ///   - fullBody: Raw `message.body`.
    ///   - selectedText: Optional currently selected substring inside the same bubble's text view.
    /// - Returns: `.none` for system events, deleted messages, or empty `fullBody`;
    ///   `.copySelectedText(selected)` when `selectedText` is non-empty;
    ///   otherwise `.copyFullMessage(fullBody)`.
    public static func resolve(
        isSystemEvent: Bool,
        isDeleted: Bool,
        fullBody: String,
        selectedText: String? = nil
    ) -> MumboMessageCopyAction {
        guard !isSystemEvent, !isDeleted, !fullBody.isEmpty else {
            return .none
        }
        if let selectedText, !selectedText.isEmpty {
            return .copySelectedText(selectedText)
        }
        return .copyFullMessage(fullBody)
    }

    /// Convenience resolver operating directly on a `MumboChatMessage`.
    public static func resolve(
        for message: MumboChatMessage,
        selectedText: String? = nil
    ) -> MumboMessageCopyAction {
        resolve(
            isSystemEvent: message.kind == .systemEvent,
            isDeleted: message.isDeleted,
            fullBody: message.body,
            selectedText: selectedText
        )
    }

    /// Safely extracts the substring covered by a UTF-16 `NSRange` from `text`.
    ///
    /// Clamps out-of-bounds trailing lengths without overflowing and returns `nil`
    /// for empty, `NSNotFound`, negative, out-of-range, or mid-surrogate ranges.
    public static func selectedSubstring(in text: String, utf16Range: NSRange) -> String? {
        guard utf16Range.location != NSNotFound,
              utf16Range.location >= 0,
              utf16Range.length > 0 else {
            return nil
        }
        let totalUTF16Length = (text as NSString).length
        guard utf16Range.location < totalUTF16Length else {
            return nil
        }
        let clampedLength = min(utf16Range.length, totalUTF16Length - utf16Range.location)
        guard clampedLength > 0 else {
            return nil
        }
        let utf16 = text.utf16
        guard let startUTF16 = utf16.index(utf16.startIndex, offsetBy: utf16Range.location, limitedBy: utf16.endIndex),
              let endUTF16 = utf16.index(startUTF16, offsetBy: clampedLength, limitedBy: utf16.endIndex),
              let startScalar = startUTF16.samePosition(in: text.unicodeScalars),
              let endScalar = endUTF16.samePosition(in: text.unicodeScalars),
              startScalar < endScalar else {
            return nil
        }
        let substring = String(text.unicodeScalars[startScalar..<endScalar])
        return substring.isEmpty ? nil : substring
    }
}
