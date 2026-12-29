using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class EmojiOnlyMessageClassifierTests
{
    public static TheoryData<string, EmojiOnlyMessageKind, string> Canonical33Vectors => new()
    {
        // SingleLarge (56 px) — 17 vectors
        { "😀", EmojiOnlyMessageKind.SingleLarge, "Single basic emoji (Emoji_Presentation)" },
        { "🔥", EmojiOnlyMessageKind.SingleLarge, "Single basic emoji (Emoji_Presentation)" },
        { "❤️", EmojiOnlyMessageKind.SingleLarge, "Text-default U+2764 + VS16 (U+FE0F)" },
        { "☀️", EmojiOnlyMessageKind.SingleLarge, "Text-default U+2600 + VS16 (U+FE0F)" },
        { "✈️", EmojiOnlyMessageKind.SingleLarge, "Text-default U+2708 + VS16 (U+FE0F)" },
        { "👍🏽", EmojiOnlyMessageKind.SingleLarge, "Base emoji + medium skin tone modifier" },
        { "👋🏻", EmojiOnlyMessageKind.SingleLarge, "Base emoji + light skin tone modifier" },
        { "👨‍👩‍👧‍👦", EmojiOnlyMessageKind.SingleLarge, "Family ZWJ sequence (1 grapheme)" },
        { "👩‍💻", EmojiOnlyMessageKind.SingleLarge, "Profession ZWJ sequence (1 grapheme)" },
        { "🏳️‍🌈", EmojiOnlyMessageKind.SingleLarge, "Rainbow flag ZWJ + VS16 sequence" },
        { "🐻‍❄️", EmojiOnlyMessageKind.SingleLarge, "Polar bear ZWJ + VS16 sequence" },
        { "🇺🇸", EmojiOnlyMessageKind.SingleLarge, "Regional indicator pair (US flag)" },
        { "🇨🇳", EmojiOnlyMessageKind.SingleLarge, "Regional indicator pair (CN flag)" },
        { "🇯🇵", EmojiOnlyMessageKind.SingleLarge, "Regional indicator pair (JP flag)" },
        { "1️⃣", EmojiOnlyMessageKind.SingleLarge, "Keycap sequence (1 + U+FE0F + U+20E3)" },
        { "#️⃣", EmojiOnlyMessageKind.SingleLarge, "Keycap sequence (# + U+FE0F + U+20E3)" },
        { "🏴󠁧󠁢󠁥󠁮󠁧󠁿", EmojiOnlyMessageKind.SingleLarge, "Tag sequence flag (England)" },

        // MultiMedium (40 px) — 2 vectors
        { " 😀  🔥 ", EmojiOnlyMessageKind.MultiMedium, "2 emoji ignoring outer/inter-emoji whitespace" },
        { "😀🔥🎉", EmojiOnlyMessageKind.MultiMedium, "3 emoji" },

        // Standard (bubble) — 14 vectors (13 canonical + empty string "")
        { "😀🔥🎉🚀", EmojiOnlyMessageKind.Standard, "4 emoji (>= 4 falls back to bubble)" },
        { "1", EmojiOnlyMessageKind.Standard, "Plain ASCII digit without U+20E3" },
        { "42", EmojiOnlyMessageKind.Standard, "Plain ASCII digits without U+20E3" },
        { "123", EmojiOnlyMessageKind.Standard, "Plain ASCII digits without U+20E3" },
        { "#", EmojiOnlyMessageKind.Standard, "Plain ASCII hash without U+20E3" },
        { "*", EmojiOnlyMessageKind.Standard, "Plain ASCII asterisk without U+20E3" },
        { "❤︎", EmojiOnlyMessageKind.Standard, "VS15 (U+FE0E) forces text presentation" },
        { "🇺", EmojiOnlyMessageKind.Standard, "Lone regional indicator" },
        { "😀!", EmojiOnlyMessageKind.Standard, "Emoji mixed with punctuation" },
        { "@maya 😀", EmojiOnlyMessageKind.Standard, "Emoji mixed with mention text" },
        { ":smile:", EmojiOnlyMessageKind.Standard, "Unconverted ASCII shortcode" },
        { "   ", EmojiOnlyMessageKind.Standard, "Whitespace only" },
        { "", EmojiOnlyMessageKind.Standard, "Empty string" },
        { "https://example.com", EmojiOnlyMessageKind.Standard, "URL text" },
    };

    [Fact]
    public void CanonicalMatrix_ContainsAll33Vectors()
    {
        Assert.Equal(33, Canonical33Vectors.Count());
    }

    [Theory]
    [MemberData(nameof(Canonical33Vectors))]
    public void Classify_MatchesCanonicalUnicodeVector(
        string input,
        EmojiOnlyMessageKind expected,
        string rationale)
    {
        EmojiOnlyMessageKind actual = EmojiOnlyMessageClassifier.Classify(input);
        Assert.True(
            actual == expected,
            $"Vector '{input}' ({rationale}): expected {expected}, got {actual}.");
    }

    [Fact]
    public void Metrics_MatchAppleBenchmarkTokens()
    {
        Assert.Equal(56.0, EmojiOnlyMessageClassifier.SingleLargeFontSize);
        Assert.Equal(40.0, EmojiOnlyMessageClassifier.MultiMediumFontSize);
        Assert.Equal(2.0, EmojiOnlyMessageClassifier.VerticalSpacing);
        Assert.Equal(56.0, EmojiOnlyMessageClassifier.GetFontSize(EmojiOnlyMessageKind.SingleLarge));
        Assert.Equal(40.0, EmojiOnlyMessageClassifier.GetFontSize(EmojiOnlyMessageKind.MultiMedium));
    }

    [Theory]
    [InlineData(null, EmojiOnlyMessageKind.Standard)]
    [InlineData("1\u20E3", EmojiOnlyMessageKind.SingleLarge)]
    [InlineData("*\uFE0F\u20E3", EmojiOnlyMessageKind.SingleLarge)]
    [InlineData("1\uFE0F", EmojiOnlyMessageKind.Standard)]
    [InlineData("🇺🇸🇨🇳", EmojiOnlyMessageKind.MultiMedium)]
    [InlineData("🇺🇸🇺", EmojiOnlyMessageKind.Standard)]
    [InlineData("\uFE0F", EmojiOnlyMessageKind.Standard)]
    [InlineData("\u200D", EmojiOnlyMessageKind.Standard)]
    [InlineData("🏽", EmojiOnlyMessageKind.Standard)]
    [InlineData("©", EmojiOnlyMessageKind.Standard)]
    [InlineData("©\uFE0F", EmojiOnlyMessageKind.SingleLarge)]
    [InlineData("🏴󠁧󠁢󠁥󠁮󠁧", EmojiOnlyMessageKind.Standard)]
    public void Classify_HandlesAdditionalEdgeCases(string? input, EmojiOnlyMessageKind expected)
    {
        Assert.Equal(expected, EmojiOnlyMessageClassifier.Classify(input));
    }

    [Theory]
    [InlineData(true, false, false)]
    [InlineData(false, true, false)]
    [InlineData(false, false, true)]
    [InlineData(true, true, true)]
    public void Classify_EligibilityGatesForceStandard(
        bool isDeleted,
        bool hasAttachments,
        bool isFailed)
    {
        Assert.Equal(
            EmojiOnlyMessageKind.Standard,
            EmojiOnlyMessageClassifier.Classify("😀", isDeleted, hasAttachments, isFailed));
        Assert.Equal(
            EmojiOnlyMessageKind.Standard,
            EmojiOnlyMessageClassifier.Classify("😀🔥", isDeleted, hasAttachments, isFailed));
    }

    [Fact]
    public void NormalizeForDisplay_StripsWhitespaceWithoutMutatingRawBody()
    {
        const string rawBody = " 😀  🔥 ";
        var message = new ChatMessage(
            Id: "msg-1",
            ChannelId: "studio-lobby",
            SenderIdentity: "maya",
            SenderDisplayName: "Maya",
            Body: rawBody,
            SentAt: DateTimeOffset.UtcNow);

        Assert.Equal(EmojiOnlyMessageKind.MultiMedium, EmojiOnlyMessageClassifier.Classify(message.Body));
        Assert.Equal("😀🔥", EmojiOnlyMessageClassifier.NormalizeForDisplay(message.Body));
        Assert.Equal(" 😀  🔥 ", message.Body);

        const string newlineSpaced = "\n\t👍🏽\u00A0\u3000🎉\n";
        Assert.Equal(EmojiOnlyMessageKind.MultiMedium, EmojiOnlyMessageClassifier.Classify(newlineSpaced));
        Assert.Equal("👍🏽🎉", EmojiOnlyMessageClassifier.NormalizeForDisplay(newlineSpaced));
    }

    [Fact]
    public void Classify_SupportsDynamicEditTransitions()
    {
        Assert.Equal(EmojiOnlyMessageKind.Standard, EmojiOnlyMessageClassifier.Classify("hello"));
        Assert.Equal(EmojiOnlyMessageKind.SingleLarge, EmojiOnlyMessageClassifier.Classify("🔥"));
        Assert.Equal(EmojiOnlyMessageKind.MultiMedium, EmojiOnlyMessageClassifier.Classify("🔥 🎉"));
        Assert.Equal(EmojiOnlyMessageKind.Standard, EmojiOnlyMessageClassifier.Classify("🔥 🔥 🔥 🔥"));
    }
}
