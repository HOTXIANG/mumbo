namespace Mumbo.Core.Models;

/// <summary>Kind of copy action displayed at the top of a message bubble context menu.</summary>
public enum MessageCopyActionKind
{
    /// <summary>No copy action (system message, deleted tombstone, or empty body).</summary>
    None = 0,
    /// <summary>Copies the exact raw message body.</summary>
    CopyMessage = 1,
    /// <summary>Copies only the active non-empty selected substring inside the bubble.</summary>
    CopySelectedText = 2,
}

/// <summary>Resolved dynamic copy action for a message bubble context menu.</summary>
public sealed record MessageCopyAction(
    MessageCopyActionKind Kind,
    string Label,
    string Text)
{
    /// <summary>Singleton action representing an omitted copy menu item.</summary>
    public static MessageCopyAction None { get; } =
        new(MessageCopyActionKind.None, string.Empty, string.Empty);
}

/// <summary>
/// Pure, offline-testable resolver deciding whether a bubble context menu shows
/// <c>"Copy Selected Text"</c> / <c>"复制所选文本"</c>, <c>"Copy"</c> / <c>"复制"</c>,
/// or omits the copy action, matching the Apple benchmark
/// (<c>docs/ui-reference/message-actions/README.md</c>).
/// </summary>
public static class MessageCopyActionPolicy
{
    public const string CopyMessageLabelEn = "Copy";
    public const string CopyMessageLabelZh = "复制";
    public const string CopySelectedTextLabelEn = "Copy Selected Text";
    public const string CopySelectedTextLabelZh = "复制所选文本";

    /// <summary>
    /// Resolves the copy action from raw message fields and <paramref name="deletedAt"/>.
    /// Never trims <paramref name="body"/> or <paramref name="selectedText"/>.
    /// </summary>
    public static MessageCopyAction Resolve(
        string? body,
        DateTimeOffset? deletedAt,
        string? selectedText,
        bool isChinese) =>
        Resolve(
            body,
            isDeleted: deletedAt is not null,
            selectedText,
            isChinese,
            isSystem: false);

    /// <summary>
    /// Resolves the copy action from explicit deletion and system flags.
    /// Never trims <paramref name="body"/> or <paramref name="selectedText"/>.
    /// </summary>
    public static MessageCopyAction Resolve(
        string? body,
        bool isDeleted,
        string? selectedText,
        bool isChinese,
        bool isSystem = false)
    {
        if (isSystem || isDeleted || string.IsNullOrEmpty(body))
        {
            return MessageCopyAction.None;
        }

        if (!string.IsNullOrEmpty(selectedText))
        {
            return new MessageCopyAction(
                MessageCopyActionKind.CopySelectedText,
                isChinese ? CopySelectedTextLabelZh : CopySelectedTextLabelEn,
                selectedText);
        }

        return new MessageCopyAction(
            MessageCopyActionKind.CopyMessage,
            isChinese ? CopyMessageLabelZh : CopyMessageLabelEn,
            body);
    }

    /// <summary>Convenience resolver operating directly on a <see cref="ChatMessage"/>.</summary>
    public static MessageCopyAction Resolve(
        ChatMessage? message,
        string? selectedText,
        bool isChinese) =>
        message is null
            ? MessageCopyAction.None
            : Resolve(
                message.Body,
                isDeleted: message.DeletedAt is not null,
                selectedText,
                isChinese,
                isSystem: message.IsSystem);
}
