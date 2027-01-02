using System.Text;

namespace Mumbo.Core.Models;

/// <summary>Layout toggle choice in the unified image message context menu.</summary>
public enum PhotoLayoutToggleAction
{
    None = 0,
    ShowAsGrid = 1,
    ShowAsStack = 2,
}

/// <summary>
/// Pure, offline-testable inventory of menu items rendered by <c>PhotoStackControl</c>'s
/// unified context menu across single images, stacked photo decks, grid tiles, and expired images,
/// replicating Apple's <c>IMessagePhotoContextMenuItems</c>
/// (<c>docs/ui-reference/ui-motion-and-chat-polish/README.md</c> §3).
/// </summary>
public sealed record PhotoContextMenuItems(
    bool ShowsCopyImage,
    bool ShowsOpenInQuickLook,
    PhotoLayoutToggleAction LayoutToggle,
    MessageCopyAction CopyTextAction,
    IReadOnlyList<string> QuickReactionEmojis,
    bool ShowsMoreEmoji,
    bool ShowsReply,
    bool ShowsEdit,
    bool ShowsReadBy,
    bool ShowsDelete)
{
    public bool HasImageActions =>
        ShowsCopyImage || ShowsOpenInQuickLook || LayoutToggle != PhotoLayoutToggleAction.None;

    public bool HasMessageActions =>
        CopyTextAction.Kind != MessageCopyActionKind.None
        || QuickReactionEmojis.Count > 0
        || ShowsMoreEmoji
        || ShowsReply
        || ShowsEdit
        || ShowsReadBy
        || ShowsDelete;
}

/// <summary>
/// Pure message reaction constants, validation, optimistic toggling, and SSE reconciliation
/// matching Apple's <c>MumboReactionPolicy</c> (<c>docs/ui-reference/message-actions/README.md</c>).
/// </summary>
public static class MessageReactionPolicy
{
    public const int MaxDistinctEmojis = 20;
    public const int MaxEmojiUtf8Bytes = 64;

    /// <summary>Canonical 6 quick-reaction emojis matching Apple <c>MumboReactionPolicy.quickEmojis</c>.</summary>
    public static IReadOnlyList<string> QuickEmojis { get; } =
    [
        "👍",
        "❤️",
        "😂",
        "🎉",
        "😮",
        "😢",
    ];

    /// <summary>Extended curated emoji palette for the native <c>More Emoji…</c> picker flyout.</summary>
    public static IReadOnlyList<string> ExtendedPickerEmojis { get; } =
    [
        "👍", "❤️", "😂", "🎉", "😮", "😢",
        "🔥", "👏", "🙏", "😍", "🤔", "👀",
        "💯", "🚀", "✨", "🙌", "😅", "🤯",
        "🥳", "😎", "🤝", "💪", "✅", "❌",
    ];

    /// <summary>
    /// Client-side sanity guard for custom emoji input before issuing a reaction request.
    /// Rejects empty, whitespace-containing, ASCII-only plain text, control chars, or oversized payloads.
    /// </summary>
    public static bool IsValidEmojiInput(string? raw, out string normalized)
    {
        normalized = string.Empty;
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }

        string trimmed = raw.Trim();
        int byteCount = Encoding.UTF8.GetByteCount(trimmed);
        if (byteCount is <= 0 or > MaxEmojiUtf8Bytes)
        {
            return false;
        }

        bool hasNonAscii = false;
        foreach (Rune rune in trimmed.EnumerateRunes())
        {
            if (Rune.IsWhiteSpace(rune) || Rune.IsControl(rune))
            {
                return false;
            }

            if (rune.Value > 0x7F)
            {
                hasNonAscii = true;
            }
        }

        if (!hasNonAscii)
        {
            return false;
        }

        normalized = trimmed;
        return true;
    }

    /// <summary>
    /// Applies an optimistic local toggle for <paramref name="emoji"/> and reports whether
    /// the toggle should issue an add (<c>PUT</c>) or remove (<c>DELETE</c>) request.
    /// </summary>
    public static (IReadOnlyList<MessageReactionSummary> Next, bool IsAdd, bool LimitExceeded) ApplyOptimisticToggle(
        IReadOnlyList<MessageReactionSummary>? existing,
        string emoji)
    {
        string target = (emoji ?? string.Empty).Trim();
        var list = existing is { Count: > 0 }
            ? new List<MessageReactionSummary>(existing)
            : new List<MessageReactionSummary>(1);

        int idx = list.FindIndex(r => string.Equals(r.Emoji, target, StringComparison.Ordinal));
        if (idx >= 0)
        {
            MessageReactionSummary current = list[idx];
            if (current.ReactedByMe)
            {
                int nextCount = current.Count - 1;
                if (nextCount <= 0)
                {
                    list.RemoveAt(idx);
                }
                else
                {
                    list[idx] = current with { Count = nextCount, ReactedByMe = false };
                }

                return (list, IsAdd: false, LimitExceeded: false);
            }

            list[idx] = current with { Count = current.Count + 1, ReactedByMe = true };
            return (list, IsAdd: true, LimitExceeded: false);
        }

        if (list.Count >= MaxDistinctEmojis)
        {
            return (list, IsAdd: true, LimitExceeded: true);
        }

        list.Add(new MessageReactionSummary(target, Count: 1, ReactedByMe: true));
        return (list, IsAdd: true, LimitExceeded: false);
    }

    /// <summary>
    /// Applies a <c>message_reactions_updated</c> SSE payload while preserving the local viewer's
    /// <c>ReactedByMe</c> flag whenever <c>payload.Actor != localIdentity</c>.
    /// </summary>
    public static IReadOnlyList<MessageReactionSummary> ApplyServerReactionUpdate(
        IReadOnlyList<MessageReactionSummary>? existing,
        MessageReactionsUpdatedPayload payload,
        string? localIdentity)
    {
        ArgumentNullException.ThrowIfNull(payload);
        string emoji = (payload.Emoji ?? string.Empty).Trim();
        var list = existing is { Count: > 0 }
            ? new List<MessageReactionSummary>(existing)
            : new List<MessageReactionSummary>(1);
        if (emoji.Length == 0)
        {
            return list;
        }

        bool isSelfActor = !string.IsNullOrWhiteSpace(localIdentity)
            && !string.IsNullOrWhiteSpace(payload.Actor)
            && string.Equals(payload.Actor.Trim(), localIdentity.Trim(), StringComparison.Ordinal);
        bool isAdded = string.Equals(payload.Action?.Trim(), "added", StringComparison.OrdinalIgnoreCase);

        int idx = list.FindIndex(r => string.Equals(r.Emoji, emoji, StringComparison.Ordinal));
        if (payload.Count <= 0)
        {
            if (idx >= 0)
            {
                list.RemoveAt(idx);
            }

            return list;
        }

        if (idx >= 0)
        {
            bool reactedByMe = isSelfActor ? isAdded : list[idx].ReactedByMe;
            list[idx] = new MessageReactionSummary(emoji, payload.Count, reactedByMe);
        }
        else
        {
            bool reactedByMe = isSelfActor && isAdded;
            list.Add(new MessageReactionSummary(emoji, payload.Count, reactedByMe));
        }

        return list;
    }

    /// <summary>Compares two reaction summary lists for exact structural equality.</summary>
    public static bool AreEqual(
        IReadOnlyList<MessageReactionSummary>? left,
        IReadOnlyList<MessageReactionSummary>? right)
    {
        int leftCount = left?.Count ?? 0;
        int rightCount = right?.Count ?? 0;
        if (leftCount != rightCount)
        {
            return false;
        }

        for (int i = 0; i < leftCount; i++)
        {
            MessageReactionSummary a = left![i];
            MessageReactionSummary b = right![i];
            if (!string.Equals(a.Emoji, b.Emoji, StringComparison.Ordinal)
                || a.Count != b.Count
                || a.ReactedByMe != b.ReactedByMe)
            {
                return false;
            }
        }

        return true;
    }
}

/// <summary>Pure authorization checks for message context actions matching OpenAPI &amp; Apple rules.</summary>
public static class MessagePermissionsPolicy
{
    public static bool CanReactOrReply(ChatMessage? message, bool isSent = true) =>
        isSent
        && message is not null
        && !message.IsSystem
        && message.DeletedAt is null
        && ComposerQuickEditResolver.IsServerConfirmed(message);

    public static bool CanEdit(ChatMessage? message, string? localIdentity, bool isSent = true) =>
        CanReactOrReply(message, isSent)
        && !string.IsNullOrWhiteSpace(localIdentity)
        && !string.IsNullOrWhiteSpace(message!.SenderIdentity)
        && string.Equals(message.SenderIdentity.Trim(), localIdentity.Trim(), StringComparison.Ordinal);

    public static bool CanDelete(
        ChatMessage? message,
        string? localIdentity,
        bool canManageMessages,
        bool isDirectConversation,
        bool isSent = true)
    {
        if (!CanReactOrReply(message, isSent))
        {
            return false;
        }

        bool isAuthor = !string.IsNullOrWhiteSpace(localIdentity)
            && !string.IsNullOrWhiteSpace(message!.SenderIdentity)
            && string.Equals(message.SenderIdentity.Trim(), localIdentity.Trim(), StringComparison.Ordinal);
        if (isAuthor)
        {
            return true;
        }

        // manage_messages applies strictly to channels, NEVER to another user's direct message.
        return !isDirectConversation && !message!.IsDirectMessage && canManageMessages;
    }
}

/// <summary>
/// Pure resolver composing unified message + image actions for <c>PhotoStackControl</c>
/// across single images, stacked decks, grid tiles, and expired placeholders.
/// </summary>
public static class PhotoContextMenuPolicy
{
    public static PhotoContextMenuItems Resolve(
        bool isExpired,
        bool canOpenQuickLook,
        PhotoLayoutToggleAction layoutToggle,
        ChatMessage? message,
        bool isSent,
        bool isChinese,
        bool canReact,
        bool hasMoreEmojiHandler,
        bool canReply,
        bool canEdit,
        bool canShowReadBy,
        bool canDelete)
    {
        bool showsCopyImage = !isExpired;
        bool showsOpenInQuickLook = !isExpired && canOpenQuickLook;

        bool messageEligible = MessagePermissionsPolicy.CanReactOrReply(message, isSent);
        MessageCopyAction copyTextAction = messageEligible
            ? MessageCopyActionPolicy.Resolve(message, selectedText: null, isChinese: isChinese)
            : MessageCopyAction.None;

        IReadOnlyList<string> quickEmojis = messageEligible && canReact
            ? MessageReactionPolicy.QuickEmojis
            : Array.Empty<string>();
        bool showsMoreEmoji = messageEligible && canReact && hasMoreEmojiHandler;
        bool showsReply = messageEligible && canReply;
        bool showsEdit = messageEligible && canEdit;
        bool showsReadBy = messageEligible && canShowReadBy;
        bool showsDelete = messageEligible && canDelete;

        return new PhotoContextMenuItems(
            ShowsCopyImage: showsCopyImage,
            ShowsOpenInQuickLook: showsOpenInQuickLook,
            LayoutToggle: layoutToggle,
            CopyTextAction: copyTextAction,
            QuickReactionEmojis: quickEmojis,
            ShowsMoreEmoji: showsMoreEmoji,
            ShowsReply: showsReply,
            ShowsEdit: showsEdit,
            ShowsReadBy: showsReadBy,
            ShowsDelete: showsDelete);
    }
}
