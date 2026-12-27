using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class MessageCopyActionPolicyTests
{
    private static ChatMessage MakeMessage(
        string body,
        bool isSystem = false,
        DateTimeOffset? deletedAt = null) =>
        new(
            Id: "msg-864",
            ChannelId: "studio-lobby",
            SenderIdentity: "maya",
            SenderDisplayName: "Maya",
            Body: body,
            SentAt: DateTimeOffset.UnixEpoch,
            IsSystem: isSystem,
            DeletedAt: deletedAt);

    [Fact]
    public void Resolve_ReturnsNone_ForDeletedSystemOrEmptyMessages()
    {
        DateTimeOffset deletedAt = DateTimeOffset.UtcNow;

        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve("secret", deletedAt, "sec", isChinese: false));
        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve("secret", isDeleted: true, "sec", isChinese: true));
        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve("Maya joined", isDeleted: false, "Maya", isChinese: false, isSystem: true));
        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve(string.Empty, deletedAt: null, "anything", isChinese: false));
        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve((string?)null, isDeleted: false, "anything", isChinese: false));

        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve(MakeMessage("Deleted", deletedAt: deletedAt), "Del", isChinese: false));
        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve(MakeMessage("System note", isSystem: true), "note", isChinese: true));
        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve(MakeMessage(string.Empty), selectedText: null, isChinese: false));
        Assert.Equal(
            MessageCopyAction.None,
            MessageCopyActionPolicy.Resolve((ChatMessage?)null, selectedText: "hi", isChinese: false));
    }

    [Theory]
    [InlineData(null, false, "Copy")]
    [InlineData("", false, "Copy")]
    [InlineData(null, true, "复制")]
    [InlineData("", true, "复制")]
    public void Resolve_ReturnsCopyMessageWithExactRawBody_WhenSelectionIsNullOrEmpty(
        string? selectedText,
        bool isChinese,
        string expectedLabel)
    {
        const string rawBody = "  😀  🔥  \nHello  ";

        MessageCopyAction action = MessageCopyActionPolicy.Resolve(
            rawBody,
            deletedAt: null,
            selectedText,
            isChinese);

        Assert.Equal(MessageCopyActionKind.CopyMessage, action.Kind);
        Assert.Equal(expectedLabel, action.Label);
        Assert.Equal(rawBody, action.Text);
    }

    [Theory]
    [InlineData("world", false, "Copy Selected Text")]
    [InlineData("world", true, "复制所选文本")]
    [InlineData(" ", false, "Copy Selected Text")]
    [InlineData("  🔥 ", true, "复制所选文本")]
    public void Resolve_ReturnsCopySelectedTextVerbatim_WhenSelectionIsNonEmpty(
        string selectedText,
        bool isChinese,
        string expectedLabel)
    {
        const string rawBody = "Hello **world**  🔥  from Mumbo";

        MessageCopyAction action = MessageCopyActionPolicy.Resolve(
            MakeMessage(rawBody),
            selectedText,
            isChinese);

        Assert.Equal(MessageCopyActionKind.CopySelectedText, action.Kind);
        Assert.Equal(expectedLabel, action.Label);
        Assert.Equal(selectedText, action.Text);
    }

    [Fact]
    public void Resolve_PreservesRawEmojiOnlyBodyWhenUnselectedAndCopiesSelectedEmojiWhenSelected()
    {
        ChatMessage emojiMessage = MakeMessage(" 😀  🔥 ");

        MessageCopyAction fullEn = MessageCopyActionPolicy.Resolve(emojiMessage, selectedText: null, isChinese: false);
        Assert.Equal(MessageCopyActionKind.CopyMessage, fullEn.Kind);
        Assert.Equal("Copy", fullEn.Label);
        Assert.Equal(" 😀  🔥 ", fullEn.Text);

        MessageCopyAction selectedZh = MessageCopyActionPolicy.Resolve(emojiMessage, selectedText: "🔥", isChinese: true);
        Assert.Equal(MessageCopyActionKind.CopySelectedText, selectedZh.Kind);
        Assert.Equal("复制所选文本", selectedZh.Label);
        Assert.Equal("🔥", selectedZh.Text);
    }

    [Fact]
    public void Resolve_TracksLiveSelectionChangesWithoutStalePayload()
    {
        ChatMessage message = MakeMessage("alpha beta gamma");

        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopyMessage, "Copy", "alpha beta gamma"),
            MessageCopyActionPolicy.Resolve(message, selectedText: null, isChinese: false));
        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopySelectedText, "Copy Selected Text", "alpha"),
            MessageCopyActionPolicy.Resolve(message, selectedText: "alpha", isChinese: false));
        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopySelectedText, "Copy Selected Text", "alpha beta"),
            MessageCopyActionPolicy.Resolve(message, selectedText: "alpha beta", isChinese: false));
        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopySelectedText, "Copy Selected Text", "gamma"),
            MessageCopyActionPolicy.Resolve(message, selectedText: "gamma", isChinese: false));
        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopyMessage, "Copy", "alpha beta gamma"),
            MessageCopyActionPolicy.Resolve(message, selectedText: string.Empty, isChinese: false));
    }

    [Fact]
    public void Resolve_SupportsComplexUnicodeEmojiSequences()
    {
        const string family = "👨‍👩‍👧‍👦";
        const string flag = "🏴󠁧󠁢󠁥󠁮󠁧󠁿";
        ChatMessage message = MakeMessage($"Hi {family} {flag}!");

        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopySelectedText, "Copy Selected Text", family),
            MessageCopyActionPolicy.Resolve(message, family, isChinese: false));
        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopySelectedText, "复制所选文本", flag),
            MessageCopyActionPolicy.Resolve(message, flag, isChinese: true));
    }

    [Fact]
    public void Resolve_SupportsCjkSelectionAndPreservesWhitespaceOnlyBody()
    {
        ChatMessage cjkMessage = MakeMessage("你好世界 Mumbo");
        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopySelectedText, "复制所选文本", "你好世界"),
            MessageCopyActionPolicy.Resolve(cjkMessage, "你好世界", isChinese: true));
        Assert.Equal(
            new MessageCopyAction(MessageCopyActionKind.CopySelectedText, "Copy Selected Text", "你好世界"),
            MessageCopyActionPolicy.Resolve(cjkMessage, "你好世界", isChinese: false));

        const string whitespaceBody = "   ";
        MessageCopyAction whitespaceAction = MessageCopyActionPolicy.Resolve(
            MakeMessage(whitespaceBody),
            selectedText: null,
            isChinese: false);
        Assert.Equal(MessageCopyActionKind.CopyMessage, whitespaceAction.Kind);
        Assert.Equal("Copy", whitespaceAction.Label);
        Assert.Equal(whitespaceBody, whitespaceAction.Text);
    }
}
