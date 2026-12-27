namespace Mumbo.Core.Models;

/// <summary>Conversation that a system notification opens when the user clicks it.</summary>
public sealed record MessageAlertTarget(string ServerKey, bool IsDirectMessage, string ConversationId)
{
    private const string ServerArgument = "server";
    private const string KindArgument = "kind";
    private const string ConversationArgument = "conversation";
    private const string ChannelKind = "channel";
    private const string DirectKind = "direct";

    public IReadOnlyDictionary<string, string> ToArguments() => new Dictionary<string, string>(StringComparer.Ordinal)
    {
        [ServerArgument] = ServerKey,
        [KindArgument] = IsDirectMessage ? DirectKind : ChannelKind,
        [ConversationArgument] = ConversationId,
    };

    /// <summary>Reads the arguments of a clicked notification.</summary>
    public static MessageAlertTarget? FromArguments(IDictionary<string, string>? arguments)
    {
        if (arguments is null
            || !arguments.TryGetValue(ServerArgument, out string? server)
            || !arguments.TryGetValue(KindArgument, out string? kind)
            || !arguments.TryGetValue(ConversationArgument, out string? conversation)
            || string.IsNullOrWhiteSpace(conversation)
            || kind is not (ChannelKind or DirectKind))
        {
            return null;
        }

        return new MessageAlertTarget(server, kind == DirectKind, conversation);
    }

    /// <summary>Leaves out the server and conversation so that logs cannot leak them.</summary>
    public override string ToString() => $"MessageAlertTarget(IsDirectMessage={IsDirectMessage})";
}

/// <summary>Text and click target of one system notification.</summary>
public sealed record MessageAlert(MessageAlertTarget Target, string Title, string Body)
{
    /// <summary>Leaves out the message text and names so that logs cannot leak them.</summary>
    public override string ToString() => $"MessageAlert(IsDirectMessage={Target.IsDirectMessage})";
}

/// <summary>What the session knows about an incoming message when it decides on a system notification.</summary>
public readonly record struct MessageAlertContext(
    bool NotificationsEnabled,
    bool IsMentionOrDirectMessage,
    bool IsNewMessage,
    bool IsOwnMessage,
    bool IsSenderIgnored,
    bool IsConversationOpen,
    bool IsWindowActive);

/// <summary>Rules and wording for system notifications. Linux uses the same rules.</summary>
public static class MessageAlertPolicy
{
    public const int MaxBodyLength = 200;

    public static bool ShouldAlert(MessageAlertContext context) =>
        context is
        {
            NotificationsEnabled: true,
            IsMentionOrDirectMessage: true,
            IsNewMessage: true,
            IsOwnMessage: false,
            IsSenderIgnored: false,
        }
        && !(context.IsConversationOpen && context.IsWindowActive);

    public static string FormatTitle(string senderName, bool isDirectMessage, bool isMentionAll, string? channelName)
    {
        if (isDirectMessage)
        {
            return senderName;
        }

        string target = isMentionAll ? "everyone" : "you";
        return string.IsNullOrWhiteSpace(channelName)
            ? $"{senderName} mentioned {target}"
            : $"{senderName} mentioned {target} in #{channelName}";
    }

    public static string FormatBody(string? messageText, bool hasAttachments, bool showMessageText)
    {
        if (!showMessageText)
        {
            return "New message";
        }

        string text = string.Join(' ', (messageText ?? string.Empty).Split(
            (char[]?)null,
            StringSplitOptions.RemoveEmptyEntries));
        if (text.Length == 0)
        {
            return hasAttachments ? "Sent an image" : "New message";
        }

        if (text.Length <= MaxBodyLength)
        {
            return text;
        }

        // Do not cut a surrogate pair in half.
        int end = char.IsHighSurrogate(text[MaxBodyLength - 1]) ? MaxBodyLength - 1 : MaxBodyLength;
        return string.Concat(text.AsSpan(0, end).TrimEnd(), "…");
    }
}
