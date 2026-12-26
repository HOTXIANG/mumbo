using System.Security.Cryptography;
using System.Text;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ChannelInfoAndE2eeTests
{
    private static Channel MakeChannel(
        string id,
        string? parentId,
        string name,
        string description = "",
        int position = 0,
        int maxUsers = 0,
        bool e2eeEnabled = false,
        string e2eeMode = "none",
        bool allowScreenShare = false,
        bool allowVideo = false) =>
        new(
            Id: id,
            ParentId: parentId,
            Name: name,
            Description: description,
            Position: position,
            MaxUsers: maxUsers,
            RoomName: $"mumbo-{id}",
            CreatedAt: "2026-01-01T00:00:00Z",
            E2eeEnabled: e2eeEnabled,
            E2eeMode: e2eeMode,
            AllowScreenShare: allowScreenShare,
            AllowVideo: allowVideo);

    [Fact]
    public void ChannelInfoFormatter_BuildChannelPath_HandlesHierarchyMissingParentAndCycles()
    {
        Channel root = MakeChannel("root", null, "Root");
        Channel gaming = MakeChannel("gaming", "root", "Gaming");
        Channel squad = MakeChannel("squad", "gaming", "Squad");
        Channel orphan = MakeChannel("orphan", "missing", "Orphan");

        Assert.Equal("Root", ChannelInfoFormatter.BuildChannelPath(root, [root, gaming, squad]));
        Assert.Equal("Root / Gaming / Squad", ChannelInfoFormatter.BuildChannelPath(squad, [root, gaming, squad]));
        Assert.Equal("Orphan", ChannelInfoFormatter.BuildChannelPath(orphan, [root, orphan]));
        Assert.Equal("Squad", ChannelInfoFormatter.BuildChannelPath(squad, null));

        Channel cycleA = MakeChannel("a", "b", "Alpha");
        Channel cycleB = MakeChannel("b", "a", "Beta");
        string cyclePath = ChannelInfoFormatter.BuildChannelPath(cycleA, [cycleA, cycleB]);
        Assert.Equal("Beta / Alpha", cyclePath);
    }

    [Theory]
    [InlineData(0, 0, "0 (unlimited)")]
    [InlineData(3, 0, "3 (unlimited)")]
    [InlineData(-2, 0, "0 (unlimited)")]
    [InlineData(2, 10, "2 / 10")]
    [InlineData(-1, 5, "0 / 5")]
    public void ChannelInfoFormatter_FormatOccupancy_MatchesExpected(int count, int maxUsers, string expected)
    {
        Assert.Equal(expected, ChannelInfoFormatter.FormatOccupancy(count, maxUsers));
    }

    [Theory]
    [InlineData(AudioQualityProfile.LowBandwidth, 32_000u, false, "Low Bandwidth · 32 kbps")]
    [InlineData(AudioQualityProfile.Voice, 48_000u, false, "Voice · 48 kbps")]
    [InlineData(AudioQualityProfile.Voice, 64_000u, true, "Voice (Hi-Res) · 64 kbps")]
    [InlineData(AudioQualityProfile.MusicHiFi, 192_000u, true, "Music Hi-Fi (Hi-Res) · 192 kbps")]
    [InlineData(AudioQualityProfile.Custom, 0u, false, "Custom · 128 kbps")]
    public void ChannelInfoFormatter_FormatAudioProfileSummary_MatchesExpected(
        AudioQualityProfile profile,
        uint bitrateBps,
        bool hiRes,
        string expected)
    {
        Assert.Equal(expected, ChannelInfoFormatter.FormatAudioProfileSummary(profile, bitrateBps, hiRes));
    }

    [Fact]
    public void ChannelInfoFormatter_PermissionsTypeDescriptionAndE2eeBadge()
    {
        Channel root = MakeChannel("root", null, "Root");
        Channel full = MakeChannel(
            "media",
            "root",
            "Media",
            description: "  Stream room  ",
            e2eeEnabled: true,
            e2eeMode: "sframe_shared_key",
            allowScreenShare: true,
            allowVideo: true);
        Channel shareOnly = MakeChannel("share", "root", "Share", allowScreenShare: true);
        Channel videoOnly = MakeChannel("video", "root", "Video", allowVideo: true);

        Assert.Equal("Audio", ChannelInfoFormatter.FormatMediaPermissionsSummary(root));
        Assert.Equal("Audio · Screen Share", ChannelInfoFormatter.FormatMediaPermissionsSummary(shareOnly));
        Assert.Equal("Audio · Video", ChannelInfoFormatter.FormatMediaPermissionsSummary(videoOnly));
        Assert.Equal("Audio · Screen Share · Video", ChannelInfoFormatter.FormatMediaPermissionsSummary(full));

        Assert.Equal("Root", ChannelInfoFormatter.FormatChannelType(root));
        Assert.Equal("Subchannel", ChannelInfoFormatter.FormatChannelType(full));

        Assert.Equal("No description provided.", ChannelInfoFormatter.FormatDescriptionOrFallback(null));
        Assert.Equal("No description provided.", ChannelInfoFormatter.FormatDescriptionOrFallback("   "));
        Assert.Equal("Stream room", ChannelInfoFormatter.FormatDescriptionOrFallback(full.Description));

        Assert.Equal("E2EE Off", ChannelInfoFormatter.FormatE2eeBadgeLabel(root));
        Assert.Equal("E2EE: sframe_shared_key", ChannelInfoFormatter.FormatE2eeBadgeLabel(full));
    }

    [Fact]
    public void ChannelPasswordPromptValidator_ValidatesTransientPasswordsWithoutTrimming()
    {
        Assert.False(ChannelPasswordPromptValidator.ValidatePassword(null).IsValid);
        Assert.False(ChannelPasswordPromptValidator.ValidatePassword(string.Empty).IsValid);
        Assert.True(ChannelPasswordPromptValidator.ValidatePassword(" ").IsValid);
        Assert.True(ChannelPasswordPromptValidator.ValidatePassword("secret").IsValid);
    }

    [Theory]
    [InlineData(401, "channel_password_required", true, false)]
    [InlineData(403, "channel_password_required", true, false)]
    [InlineData(403, "invalid_channel_password", true, true)]
    [InlineData(401, "incorrect_password", true, true)]
    [InlineData(403, "password_required", true, false)]
    [InlineData(400, "channel_password_required", false, false)]
    [InlineData(403, "forbidden", false, false)]
    [InlineData(404, "invalid_password", false, false)]
    public void ChannelPasswordPromptValidator_ClassifiesHttpChallenges(
        int statusCode,
        string errorCode,
        bool expectedChallenge,
        bool expectedInvalid)
    {
        Assert.Equal(expectedChallenge, ChannelPasswordPromptValidator.IsPasswordChallengeError(statusCode, errorCode));
        Assert.Equal(expectedInvalid, ChannelPasswordPromptValidator.IsInvalidPasswordError(statusCode, errorCode));
    }

    [Fact]
    public void ChannelPasswordPromptValidator_FormatsMessages()
    {
        Assert.Equal(
            "A password is required to join \"VIP\".",
            ChannelPasswordPromptValidator.FormatChallengeMessage(403, "channel_password_required", "VIP"));
        Assert.Equal(
            "Incorrect password for \"VIP\". Please try again.",
            ChannelPasswordPromptValidator.FormatChallengeMessage(403, "invalid_channel_password", "VIP"));
        Assert.Equal(
            "Unable to join this channel.",
            ChannelPasswordPromptValidator.FormatChallengeMessage(500, "server_error", null));
    }

    [Fact]
    public void E2eeModeExtensions_RoundTripsModesAndNativeInputModes()
    {
        Assert.Equal("none", E2eeMode.None.ToWireName());
        Assert.Equal("sframe_shared_key", E2eeMode.SframeSharedKey.ToWireName());
        Assert.Equal("sframe_ratchet", E2eeMode.SframeRatchet.ToWireName());

        Assert.Equal(E2eeMode.None, E2eeModeExtensions.ParseMode(null));
        Assert.Equal(E2eeMode.None, E2eeModeExtensions.ParseMode("unknown"));
        Assert.Equal(E2eeMode.SframeSharedKey, E2eeModeExtensions.ParseMode("sframe_shared_key"));
        Assert.Equal(E2eeMode.SframeSharedKey, E2eeModeExtensions.ParseMode("SHARED_KEY"));
        Assert.Equal(E2eeMode.SframeRatchet, E2eeModeExtensions.ParseMode("sframe_ratchet"));
        Assert.Equal(E2eeMode.SframeRatchet, E2eeModeExtensions.ParseMode("ratchet"));

        Assert.Equal("pbkdf2", E2eeMode.SframeSharedKey.ToKdfName());
        Assert.Equal("hkdf", E2eeMode.SframeRatchet.ToKdfName());
        Assert.Equal("none", E2eeMode.None.ToKdfName());

        Assert.Equal(MumboVoiceNative.E2eeInputPassphrase, E2eeKeyInputMode.Passphrase.ToNativeInputMode());
        Assert.Equal(MumboVoiceNative.E2eeInputRawBytes, E2eeKeyInputMode.RawHex.ToNativeInputMode());
        Assert.Equal(MumboVoiceNative.E2eeInputRawBytes, E2eeKeyInputMode.RawBase64.ToNativeInputMode());
    }

    [Fact]
    public void E2eeKeyValidator_KeyIndexValidationAndClamping()
    {
        Assert.Equal(0, E2eeKeyValidator.ClampKeyIndex(-5));
        Assert.Equal(15, E2eeKeyValidator.ClampKeyIndex(99));
        Assert.Equal(7, E2eeKeyValidator.ClampKeyIndex(7));
        Assert.True(E2eeKeyValidator.ValidateKeyIndex(0).IsValid);
        Assert.True(E2eeKeyValidator.ValidateKeyIndex(15).IsValid);
        Assert.False(E2eeKeyValidator.ValidateKeyIndex(-1).IsValid);
        Assert.False(E2eeKeyValidator.ValidateKeyIndex(16).IsValid);
    }

    [Fact]
    public void E2eeKeyValidator_TryValidateAndDecode_PassphraseRulesAndNoLeak()
    {
        E2eeKeyValidationResult disabled = E2eeKeyValidator.TryValidateAndDecode(
            "ignored", E2eeMode.None, E2eeKeyInputMode.Passphrase, out byte[] disabledBytes);
        Assert.True(disabled.IsValid);
        Assert.Empty(disabledBytes);

        E2eeKeyValidationResult empty = E2eeKeyValidator.TryValidateAndDecode(
            "", E2eeMode.SframeSharedKey, E2eeKeyInputMode.Passphrase, out byte[] emptyBytes);
        Assert.False(empty.IsValid);
        Assert.Empty(emptyBytes);

        const string shortSecret = "too-short-pw";
        E2eeKeyValidationResult tooShort = E2eeKeyValidator.TryValidateAndDecode(
            shortSecret, E2eeMode.SframeSharedKey, E2eeKeyInputMode.Passphrase, out byte[] shortBytes);
        Assert.False(tooShort.IsValid);
        Assert.Empty(shortBytes);
        Assert.DoesNotContain(shortSecret, tooShort.ErrorMessage ?? string.Empty, StringComparison.Ordinal);

        // Multi-byte UTF-8: 6 CJK chars = 18 UTF-8 bytes (>= 16)
        const string multibytePassphrase = "测试密钥材料";
        Assert.True(Encoding.UTF8.GetByteCount(multibytePassphrase) >= E2eeKeyValidator.MinPassphraseBytes);
        E2eeKeyValidationResult ok = E2eeKeyValidator.TryValidateAndDecode(
            multibytePassphrase, E2eeMode.SframeSharedKey, E2eeKeyInputMode.Passphrase, out byte[] okBytes);
        try
        {
            Assert.True(ok.IsValid);
            Assert.Equal(18, ok.ByteCount);
            Assert.Equal(18, okBytes.Length);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(okBytes);
        }
    }

    [Fact]
    public void E2eeKeyValidator_TryValidateAndDecode_RawHexAndBase64()
    {
        string hex32 = string.Concat(Enumerable.Repeat("aB", 32));
        string hexWithSpaces = string.Join(" ", Enumerable.Repeat("0f1e", 16));

        Assert.True(E2eeKeyValidator.TryDecodeHex(hexWithSpaces, out byte[]? spacedBytes));
        Assert.NotNull(spacedBytes);
        Assert.Equal(32, spacedBytes.Length);
        CryptographicOperations.ZeroMemory(spacedBytes);

        Assert.False(E2eeKeyValidator.TryDecodeHex("abc", out _));
        Assert.False(E2eeKeyValidator.TryDecodeHex("zzzz", out _));
        Assert.False(E2eeKeyValidator.TryDecodeHex("   ", out _));

        E2eeKeyValidationResult validHex = E2eeKeyValidator.TryValidateAndDecode(
            hex32, E2eeMode.SframeRatchet, E2eeKeyInputMode.RawHex, out byte[] hexBytes);
        try
        {
            Assert.True(validHex.IsValid);
            Assert.Equal(32, hexBytes.Length);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(hexBytes);
        }

        string shortHex = new('a', 32); // 16 bytes (< 32)
        E2eeKeyValidationResult shortHexResult = E2eeKeyValidator.TryValidateAndDecode(
            shortHex, E2eeMode.SframeRatchet, E2eeKeyInputMode.RawHex, out _);
        Assert.False(shortHexResult.IsValid);
        Assert.DoesNotContain(shortHex, shortHexResult.ErrorMessage ?? string.Empty, StringComparison.Ordinal);

        byte[] raw32 = new byte[32];
        for (int i = 0; i < raw32.Length; i++)
        {
            raw32[i] = (byte)(i + 1);
        }

        string b64Valid = Convert.ToBase64String(raw32);
        string b64Short = Convert.ToBase64String(raw32[..16]);

        E2eeKeyValidationResult validB64 = E2eeKeyValidator.TryValidateAndDecode(
            $"  {b64Valid}  ", E2eeMode.SframeRatchet, E2eeKeyInputMode.RawBase64, out byte[] b64Bytes);
        try
        {
            Assert.True(validB64.IsValid);
            Assert.Equal(raw32, b64Bytes);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(b64Bytes);
        }

        Assert.False(E2eeKeyValidator.TryValidateAndDecode(
            b64Short, E2eeMode.SframeRatchet, E2eeKeyInputMode.RawBase64, out _).IsValid);
        Assert.False(E2eeKeyValidator.TryValidateAndDecode(
            "not-valid-base64!!!", E2eeMode.SframeRatchet, E2eeKeyInputMode.RawBase64, out _).IsValid);
    }

    [Fact]
    public void E2eeKeyValidator_RedactsErrorsAndFormatsStatusLabels()
    {
        Assert.Equal("Active (Encrypted)", E2eeKeyValidator.FormatStatusBadgeLabel(E2eeStatusState.Active));
        Assert.Equal("Key Mismatch / Missing Key", E2eeKeyValidator.FormatStatusBadgeLabel(E2eeStatusState.KeyMismatch));
        Assert.Equal("Error", E2eeKeyValidator.FormatStatusBadgeLabel(E2eeStatusState.Error));
        Assert.Equal("Disabled", E2eeKeyValidator.FormatStatusBadgeLabel(E2eeStatusState.Disabled));
        Assert.Equal("PBKDF2", E2eeKeyValidator.FormatKdfBadgeLabel("pbkdf2"));
        Assert.Equal("NONE", E2eeKeyValidator.FormatKdfBadgeLabel(null));

        string redacted = E2eeKeyValidator.FormatRedactedError(
            "Failed e2ee_key=supersecret123456 Bearer abcdefghij",
            "invalid_arg");
        Assert.DoesNotContain("supersecret123456", redacted, StringComparison.Ordinal);
        Assert.DoesNotContain("abcdefghij", redacted, StringComparison.Ordinal);
        Assert.Contains("[redacted]", redacted, StringComparison.Ordinal);

        var status = new E2eeStatusSnapshot(
            Enabled: true,
            State: E2eeStatusState.Active,
            Mode: E2eeMode.SframeSharedKey,
            Kdf: "pbkdf2",
            KeyIndex: 3,
            Epoch: 2,
            RequiresE2ee: true);
        string text = status.ToString();
        Assert.Contains("enabled=True", text, StringComparison.Ordinal);
        Assert.Contains("mode=sframe_shared_key", text, StringComparison.Ordinal);
        Assert.Contains("keyIndex=3", text, StringComparison.Ordinal);
        Assert.Contains("epoch=2", text, StringComparison.Ordinal);

        Assert.NotEmpty(E2eeKeyValidator.FormatPolicyErrorDescription(E2eeKeyValidator.IncompatibleGrantCode));
        Assert.NotEmpty(E2eeKeyValidator.FormatPolicyErrorDescription(E2eeKeyValidator.AgentForbiddenCode));
        Assert.NotEmpty(E2eeKeyValidator.FormatPolicyErrorDescription(E2eeKeyValidator.RecordingForbiddenCode));
    }

    [Fact]
    public void E2eeKeyValidator_GenerateEphemeralKeyBytes_ReturnsUnique256BitKeys()
    {
        byte[] a = E2eeKeyValidator.GenerateEphemeralKeyBytes();
        byte[] b = E2eeKeyValidator.GenerateEphemeralKeyBytes();
        try
        {
            Assert.Equal(32, a.Length);
            Assert.Equal(32, b.Length);
            Assert.False(a.SequenceEqual(new byte[32]));
            Assert.False(a.SequenceEqual(b));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(a);
            CryptographicOperations.ZeroMemory(b);
        }
    }

    [Fact]
    public async Task MumboSessionStore_E2eeLifecycle_ZeroizesCallerBuffersAndUpdatesRedactedStatus()
    {
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(transport);

        Assert.False(session.E2eeStatus.Enabled);
        Assert.Equal(E2eeStatusState.Disabled, session.E2eeStatus.State);

        byte[] keyA = Encoding.UTF8.GetBytes("a-strong-test-passphrase-1234");
        E2eeStatusSnapshot configured = await session.ConfigureE2eeAsync(
            keyA, E2eeMode.SframeSharedKey, E2eeKeyInputMode.Passphrase, keyIndex: 2);

        Assert.True(configured.Enabled);
        Assert.Equal(E2eeStatusState.Active, configured.State);
        Assert.Equal(E2eeMode.SframeSharedKey, configured.Mode);
        Assert.Equal("pbkdf2", configured.Kdf);
        Assert.Equal(2, configured.KeyIndex);
        Assert.Equal(0, configured.Epoch);
        Assert.All(keyA, b => Assert.Equal(0, b));

        byte[] keyB = E2eeKeyValidator.GenerateEphemeralKeyBytes();
        E2eeStatusSnapshot rotated = await session.RotateE2eeKeyAsync(
            keyB, E2eeKeyInputMode.RawHex, keyIndex: -1);

        Assert.True(rotated.Enabled);
        Assert.Equal(3, rotated.KeyIndex);
        Assert.Equal(1, rotated.Epoch);
        Assert.All(keyB, b => Assert.Equal(0, b));

        E2eeStatusSnapshot ratcheted = await session.RatchetE2eeKeyAsync();
        Assert.True(ratcheted.Enabled);
        Assert.Equal(3, ratcheted.KeyIndex);
        Assert.Equal(2, ratcheted.Epoch);

        E2eeStatusSnapshot cleared = await session.ClearE2eeKeysAsync();
        Assert.False(cleared.Enabled);
        Assert.Equal(E2eeStatusState.Disabled, cleared.State);
        Assert.Equal(E2eeMode.None, cleared.Mode);
    }
}
