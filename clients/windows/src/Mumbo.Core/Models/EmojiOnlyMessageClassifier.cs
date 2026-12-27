using System.Globalization;
using System.Text;

namespace Mumbo.Core.Models;

/// <summary>
/// Presentation mode for chat messages based on standalone Unicode emoji grapheme count,
/// matching the Apple benchmark (<c>docs/ui-reference/imessage-chat-v2/README.md</c>).
/// </summary>
public enum EmojiOnlyMessageKind
{
    /// <summary>Standard bubble presentation (0, &gt;= 4 emoji, mixed content, or ineligible state).</summary>
    Standard = 0,
    /// <summary>Exactly 1 valid emoji grapheme cluster rendered bubbleless at 56 px.</summary>
    SingleLarge = 1,
    /// <summary>2 to 3 valid emoji grapheme clusters rendered bubbleless at 40 px.</summary>
    MultiMedium = 2,
}

/// <summary>
/// Pure, zero-dependency classifier determining whether a chat message renders as
/// bubbleless large/medium emoji following Apple iMessage parity rules.
/// </summary>
public static class EmojiOnlyMessageClassifier
{
    public const double SingleLargeFontSize = 56.0;
    public const double MultiMediumFontSize = 40.0;
    public const double VerticalSpacing = 2.0;

    private const int Vs15 = 0xFE0E;
    private const int Vs16 = 0xFE0F;
    private const int Zwj = 0x200D;
    private const int CombiningEnclosingKeycap = 0x20E3;
    private const int RegionalIndicatorStart = 0x1F1E6;
    private const int RegionalIndicatorEnd = 0x1F1FF;
    private const int SkinToneStart = 0x1F3FB;
    private const int SkinToneEnd = 0x1F3FF;
    private const int TagFlagStart = 0x1F3F4;
    private const int TagMiddleStart = 0xE0020;
    private const int TagMiddleEnd = 0xE007E;
    private const int TagFlagEnd = 0xE007F;

    // Sorted, non-overlapping Unicode Emoji_Presentation ranges (Emoji 16.0 / Unicode 16.0 parity).
    private static readonly (int Start, int End)[] EmojiPresentationRanges =
    [
        (0x231A, 0x231B),
        (0x23E9, 0x23EC),
        (0x23F0, 0x23F0),
        (0x23F3, 0x23F3),
        (0x25FD, 0x25FE),
        (0x2614, 0x2615),
        (0x2648, 0x2653),
        (0x267F, 0x267F),
        (0x2693, 0x2693),
        (0x26A1, 0x26A1),
        (0x26AA, 0x26AB),
        (0x26BD, 0x26BE),
        (0x26C4, 0x26C5),
        (0x26CE, 0x26CE),
        (0x26D4, 0x26D4),
        (0x26EA, 0x26EA),
        (0x26F2, 0x26F3),
        (0x26F5, 0x26F5),
        (0x26FA, 0x26FA),
        (0x26FD, 0x26FD),
        (0x2705, 0x2705),
        (0x270A, 0x270B),
        (0x2728, 0x2728),
        (0x274C, 0x274C),
        (0x274E, 0x274E),
        (0x2753, 0x2755),
        (0x2757, 0x2757),
        (0x2795, 0x2797),
        (0x27B0, 0x27B0),
        (0x27BF, 0x27BF),
        (0x2B1B, 0x2B1C),
        (0x2B50, 0x2B50),
        (0x2B55, 0x2B55),
        (0x1F004, 0x1F004),
        (0x1F0CF, 0x1F0CF),
        (0x1F18E, 0x1F18E),
        (0x1F191, 0x1F19A),
        (0x1F1E6, 0x1F1FF),
        (0x1F201, 0x1F201),
        (0x1F21A, 0x1F21A),
        (0x1F22F, 0x1F22F),
        (0x1F232, 0x1F236),
        (0x1F238, 0x1F23A),
        (0x1F250, 0x1F251),
        (0x1F300, 0x1F320),
        (0x1F32D, 0x1F335),
        (0x1F337, 0x1F37C),
        (0x1F37E, 0x1F393),
        (0x1F3A0, 0x1F3CA),
        (0x1F3CF, 0x1F3D3),
        (0x1F3E0, 0x1F3F0),
        (0x1F3F4, 0x1F3F4),
        (0x1F3F8, 0x1F43E),
        (0x1F440, 0x1F440),
        (0x1F442, 0x1F4FC),
        (0x1F4FF, 0x1F53D),
        (0x1F54B, 0x1F54E),
        (0x1F550, 0x1F567),
        (0x1F57A, 0x1F57A),
        (0x1F595, 0x1F596),
        (0x1F5A4, 0x1F5A4),
        (0x1F5FB, 0x1F64F),
        (0x1F680, 0x1F6C5),
        (0x1F6CC, 0x1F6CC),
        (0x1F6D0, 0x1F6D2),
        (0x1F6D5, 0x1F6D8),
        (0x1F6DC, 0x1F6DF),
        (0x1F6EB, 0x1F6EC),
        (0x1F6F4, 0x1F6FC),
        (0x1F7E0, 0x1F7EB),
        (0x1F7F0, 0x1F7F0),
        (0x1F90C, 0x1F93A),
        (0x1F93C, 0x1F945),
        (0x1F947, 0x1F9FF),
        (0x1FA70, 0x1FA7C),
        (0x1FA80, 0x1FA8A),
        (0x1FA8E, 0x1FAC6),
        (0x1FAC8, 0x1FAC8),
        (0x1FACD, 0x1FADC),
        (0x1FADF, 0x1FAEA),
        (0x1FAEF, 0x1FAF8),
    ];

    // Sorted, non-overlapping text-default Emoji ranges (Emoji=Yes, excluding Emoji_Presentation and Emoji_Modifier).
    private static readonly (int Start, int End)[] TextDefaultEmojiRanges =
    [
        (0x0023, 0x0023),
        (0x002A, 0x002A),
        (0x0030, 0x0039),
        (0x00A9, 0x00A9),
        (0x00AE, 0x00AE),
        (0x203C, 0x203C),
        (0x2049, 0x2049),
        (0x2122, 0x2122),
        (0x2139, 0x2139),
        (0x2194, 0x2199),
        (0x21A9, 0x21AA),
        (0x2328, 0x2328),
        (0x23CF, 0x23CF),
        (0x23ED, 0x23EF),
        (0x23F1, 0x23F2),
        (0x23F8, 0x23FA),
        (0x24C2, 0x24C2),
        (0x25AA, 0x25AB),
        (0x25B6, 0x25B6),
        (0x25C0, 0x25C0),
        (0x25FB, 0x25FC),
        (0x2600, 0x2604),
        (0x260E, 0x260E),
        (0x2611, 0x2611),
        (0x2618, 0x2618),
        (0x261D, 0x261D),
        (0x2620, 0x2620),
        (0x2622, 0x2623),
        (0x2626, 0x2626),
        (0x262A, 0x262A),
        (0x262E, 0x262F),
        (0x2638, 0x263A),
        (0x2640, 0x2640),
        (0x2642, 0x2642),
        (0x265F, 0x2660),
        (0x2663, 0x2663),
        (0x2665, 0x2666),
        (0x2668, 0x2668),
        (0x267B, 0x267B),
        (0x267E, 0x267E),
        (0x2692, 0x2692),
        (0x2694, 0x2697),
        (0x2699, 0x2699),
        (0x269B, 0x269C),
        (0x26A0, 0x26A0),
        (0x26A7, 0x26A7),
        (0x26B0, 0x26B1),
        (0x26C8, 0x26C8),
        (0x26CF, 0x26CF),
        (0x26D1, 0x26D1),
        (0x26D3, 0x26D3),
        (0x26E9, 0x26E9),
        (0x26F0, 0x26F1),
        (0x26F4, 0x26F4),
        (0x26F7, 0x26F9),
        (0x2702, 0x2702),
        (0x2708, 0x2709),
        (0x270C, 0x270D),
        (0x270F, 0x270F),
        (0x2712, 0x2712),
        (0x2714, 0x2714),
        (0x2716, 0x2716),
        (0x271D, 0x271D),
        (0x2721, 0x2721),
        (0x2733, 0x2734),
        (0x2744, 0x2744),
        (0x2747, 0x2747),
        (0x2763, 0x2764),
        (0x27A1, 0x27A1),
        (0x2934, 0x2935),
        (0x2B05, 0x2B07),
        (0x3030, 0x3030),
        (0x303D, 0x303D),
        (0x3297, 0x3297),
        (0x3299, 0x3299),
        (0x1F170, 0x1F171),
        (0x1F17E, 0x1F17F),
        (0x1F202, 0x1F202),
        (0x1F237, 0x1F237),
        (0x1F321, 0x1F321),
        (0x1F324, 0x1F32C),
        (0x1F336, 0x1F336),
        (0x1F37D, 0x1F37D),
        (0x1F396, 0x1F397),
        (0x1F399, 0x1F39B),
        (0x1F39E, 0x1F39F),
        (0x1F3CB, 0x1F3CE),
        (0x1F3D4, 0x1F3DF),
        (0x1F3F3, 0x1F3F3),
        (0x1F3F5, 0x1F3F5),
        (0x1F3F7, 0x1F3F7),
        (0x1F43F, 0x1F43F),
        (0x1F441, 0x1F441),
        (0x1F4FD, 0x1F4FD),
        (0x1F549, 0x1F54A),
        (0x1F56F, 0x1F570),
        (0x1F573, 0x1F579),
        (0x1F587, 0x1F587),
        (0x1F58A, 0x1F58D),
        (0x1F590, 0x1F590),
        (0x1F5A5, 0x1F5A5),
        (0x1F5A8, 0x1F5A8),
        (0x1F5B1, 0x1F5B2),
        (0x1F5BC, 0x1F5BC),
        (0x1F5C2, 0x1F5C4),
        (0x1F5D1, 0x1F5D3),
        (0x1F5DC, 0x1F5DE),
        (0x1F5E1, 0x1F5E1),
        (0x1F5E3, 0x1F5E3),
        (0x1F5E8, 0x1F5E8),
        (0x1F5EF, 0x1F5EF),
        (0x1F5F3, 0x1F5F3),
        (0x1F5FA, 0x1F5FA),
        (0x1F6CB, 0x1F6CB),
        (0x1F6CD, 0x1F6CF),
        (0x1F6E0, 0x1F6E5),
        (0x1F6E9, 0x1F6E9),
        (0x1F6F0, 0x1F6F0),
        (0x1F6F3, 0x1F6F3),
    ];

    /// <summary>
    /// Classifies <paramref name="body"/> after applying bubbleless eligibility gates.
    /// </summary>
    public static EmojiOnlyMessageKind Classify(
        string? body,
        bool isDeleted = false,
        bool hasAttachments = false,
        bool isFailed = false)
    {
        if (isDeleted || hasAttachments || isFailed || string.IsNullOrWhiteSpace(body))
        {
            return EmojiOnlyMessageKind.Standard;
        }

        int count = 0;
        var runStart = 0;
        var index = 0;

        while (index < body.Length)
        {
            if (!Rune.TryGetRuneAt(body, index, out Rune rune))
            {
                return EmojiOnlyMessageKind.Standard;
            }

            if (Rune.IsWhiteSpace(rune))
            {
                if (index > runStart)
                {
                    if (!CountEmojiRun(body.AsSpan(runStart, index - runStart), ref count))
                    {
                        return EmojiOnlyMessageKind.Standard;
                    }
                }

                index += rune.Utf16SequenceLength;
                runStart = index;
                continue;
            }

            index += rune.Utf16SequenceLength;
        }

        if (index > runStart)
        {
            if (!CountEmojiRun(body.AsSpan(runStart, index - runStart), ref count))
            {
                return EmojiOnlyMessageKind.Standard;
            }
        }

        return count switch
        {
            1 => EmojiOnlyMessageKind.SingleLarge,
            2 or 3 => EmojiOnlyMessageKind.MultiMedium,
            _ => EmojiOnlyMessageKind.Standard,
        };
    }

    /// <summary>
    /// Returns the display font size in logical pixels for <paramref name="kind"/>.
    /// </summary>
    public static double GetFontSize(EmojiOnlyMessageKind kind) => kind switch
    {
        EmojiOnlyMessageKind.SingleLarge => SingleLargeFontSize,
        EmojiOnlyMessageKind.MultiMedium => MultiMediumFontSize,
        _ => 14.0,
    };

    /// <summary>
    /// Strips leading, trailing, and inter-emoji Unicode whitespace for tidy bubbleless display
    /// without ever mutating <paramref name="body"/> (so <c>Copy</c> preserves the exact raw text).
    /// </summary>
    public static string NormalizeForDisplay(string? body)
    {
        if (string.IsNullOrEmpty(body))
        {
            return string.Empty;
        }

        var builder = new StringBuilder(body.Length);
        int index = 0;
        while (index < body.Length)
        {
            if (!Rune.TryGetRuneAt(body, index, out Rune rune))
            {
                builder.Append(body[index]);
                index++;
                continue;
            }

            if (!Rune.IsWhiteSpace(rune))
            {
                builder.Append(body, index, rune.Utf16SequenceLength);
            }

            index += rune.Utf16SequenceLength;
        }

        return builder.ToString();
    }

    private static bool CountEmojiRun(ReadOnlySpan<char> run, ref int count)
    {
        var clusters = SplitRunIntoEmojiClusters(run);
        if (clusters is null)
        {
            return false;
        }

        foreach (var cluster in clusters)
        {
            if (!IsValidEmojiCluster(cluster))
            {
                return false;
            }

            count++;
            if (count >= 4)
            {
                return false;
            }
        }

        return true;
    }

    private static List<List<int>>? SplitRunIntoEmojiClusters(ReadOnlySpan<char> run)
    {
        var result = new List<List<int>>();
        var runString = run.ToString();
        TextElementEnumerator enumerator = StringInfo.GetTextElementEnumerator(runString);

        while (enumerator.MoveNext())
        {
            string element = enumerator.GetTextElement();
            var scalars = TryDecodeRunes(element);
            if (scalars is null || scalars.Count == 0)
            {
                return null;
            }

            if (result.Count > 0 && ShouldCoalesce(result[^1], scalars))
            {
                result[^1].AddRange(scalars);
            }
            else
            {
                result.Add(scalars);
            }
        }

        return result;
    }

    private static List<int>? TryDecodeRunes(string text)
    {
        var scalars = new List<int>(text.Length);
        int index = 0;
        while (index < text.Length)
        {
            if (!Rune.TryGetRuneAt(text, index, out Rune rune))
            {
                return null;
            }

            scalars.Add(rune.Value);
            index += rune.Utf16SequenceLength;
        }

        return scalars;
    }

    private static bool ShouldCoalesce(List<int> previous, List<int> next)
    {
        int prevLast = previous[^1];
        int nextFirst = next[0];

        // Keep ZWJ sequences atomic even if an older ICU/StringInfo build splits them.
        if (prevLast == Zwj || nextFirst == Zwj)
        {
            return true;
        }

        // Keep variation selectors, skin-tone modifiers, and keycap combiners attached.
        if (nextFirst is Vs15 or Vs16 or CombiningEnclosingKeycap || IsEmojiModifier(nextFirst))
        {
            return true;
        }

        // Keep subdivision tag flag sequences (U+1F3F4 + U+E0020..U+E007E... + U+E007F) atomic.
        if (previous[0] == TagFlagStart
            && prevLast != TagFlagEnd
            && IsTagScalar(nextFirst))
        {
            return true;
        }

        // Keep regional indicator flag pairs atomic (only 2-scalar pairs; leave odd 3rd unpaired).
        if (previous.Count == 1
            && next.Count == 1
            && IsRegionalIndicator(previous[0])
            && IsRegionalIndicator(nextFirst))
        {
            return true;
        }

        return false;
    }

    private static bool IsValidEmojiCluster(List<int> scalars)
    {
        if (scalars.Count == 0)
        {
            return false;
        }

        // Explicit text presentation selector (VS15) disqualifies the cluster.
        foreach (int scalar in scalars)
        {
            if (scalar == Vs15)
            {
                return false;
            }
        }

        // Keycap sequence: [0-9#*] + optional U+FE0F + U+20E3 (length 2 or 3).
        if (scalars.Count == 2
            && IsKeycapBase(scalars[0])
            && scalars[1] == CombiningEnclosingKeycap)
        {
            return true;
        }

        if (scalars.Count == 3
            && IsKeycapBase(scalars[0])
            && scalars[1] == Vs16
            && scalars[2] == CombiningEnclosingKeycap)
        {
            return true;
        }

        // Regional indicator flag pair: exactly 2 scalars in U+1F1E6..U+1F1FF.
        bool hasRegionalIndicator = false;
        foreach (int scalar in scalars)
        {
            if (IsRegionalIndicator(scalar))
            {
                hasRegionalIndicator = true;
                break;
            }
        }

        if (hasRegionalIndicator)
        {
            return scalars.Count == 2
                && IsRegionalIndicator(scalars[0])
                && IsRegionalIndicator(scalars[1]);
        }

        // Tag sequence flag: U+1F3F4 + one or more U+E0020..U+E007E + U+E007F.
        if (scalars.Count >= 3
            && scalars[0] == TagFlagStart
            && scalars[^1] == TagFlagEnd)
        {
            bool allTagsValid = true;
            for (int i = 1; i < scalars.Count - 1; i++)
            {
                if (!IsTagMiddle(scalars[i]))
                {
                    allTagsValid = false;
                    break;
                }
            }

            if (allTagsValid)
            {
                return true;
            }
        }

        // General emoji cluster: require at least one emoji-presentation scalar or VS16,
        // at least one actual non-keycap-base emoji scalar (rejecting lone VS16/ZWJ/modifier
        // and plain 0-9/#/ * without U+20E3), and every scalar must be a valid emoji component.
        bool hasEmojiPresentationOrVs16 = false;
        bool hasEmojiScalar = false;

        foreach (int scalar in scalars)
        {
            bool isModifier = IsEmojiModifier(scalar);
            bool isPresentation = !isModifier && IsEmojiPresentation(scalar);
            bool isTextDefaultEmoji = !IsKeycapBase(scalar) && IsTextDefaultEmoji(scalar);
            bool isComponent = isPresentation
                || isTextDefaultEmoji
                || isModifier
                || scalar == Zwj
                || scalar == Vs16;

            if (!isComponent)
            {
                return false;
            }

            if (isPresentation || scalar == Vs16)
            {
                hasEmojiPresentationOrVs16 = true;
            }

            if (isPresentation || isTextDefaultEmoji)
            {
                hasEmojiScalar = true;
            }
        }

        return hasEmojiPresentationOrVs16 && hasEmojiScalar;
    }

    private static bool IsKeycapBase(int scalar) =>
        (scalar >= 0x30 && scalar <= 0x39) || scalar == 0x23 || scalar == 0x2A;

    private static bool IsRegionalIndicator(int scalar) =>
        scalar >= RegionalIndicatorStart && scalar <= RegionalIndicatorEnd;

    private static bool IsEmojiModifier(int scalar) =>
        scalar >= SkinToneStart && scalar <= SkinToneEnd;

    private static bool IsTagMiddle(int scalar) =>
        scalar >= TagMiddleStart && scalar <= TagMiddleEnd;

    private static bool IsTagScalar(int scalar) =>
        scalar >= TagMiddleStart && scalar <= TagFlagEnd;

    private static bool IsEmojiPresentation(int scalar) =>
        IsInRanges(EmojiPresentationRanges, scalar);

    private static bool IsTextDefaultEmoji(int scalar) =>
        IsInRanges(TextDefaultEmojiRanges, scalar);

    private static bool IsInRanges((int Start, int End)[] ranges, int scalar)
    {
        int low = 0;
        int high = ranges.Length - 1;

        while (low <= high)
        {
            int mid = low + ((high - low) >> 1);
            var (start, end) = ranges[mid];
            if (scalar < start)
            {
                high = mid - 1;
            }
            else if (scalar > end)
            {
                low = mid + 1;
            }
            else
            {
                return true;
            }
        }

        return false;
    }
}
