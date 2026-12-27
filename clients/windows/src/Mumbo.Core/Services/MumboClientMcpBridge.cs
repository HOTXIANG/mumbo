using System.Text.Json;
using System.Text.Json.Serialization;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.VoiceAi;

namespace Mumbo.Core.Services;

/// <summary>
/// Redacted connection lifecycle snapshot aligned with Rust <c>VoiceConnectionState</c>
/// in <c>core/crates/mumbo-core/src/mcp.rs</c>.
/// </summary>
public sealed record ClientMcpConnectionStateSnapshot(
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("room_name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? RoomName = null);

/// <summary>
/// Strictly redacted canonical v2 client state snapshot aligned with Rust
/// <c>ClientDebugState</c> (<c>client_get_state</c> / <c>mumbo-client://state</c>).
/// Never contains JWTs, join tokens, passwords, WHIP stream keys, ingest URLs,
/// or message text bodies.
/// </summary>
public sealed record ClientMcpSanitizedSnapshot(
    [property: JsonPropertyName("platform")] string Platform,
    [property: JsonPropertyName("server_url")] string? ServerUrl,
    [property: JsonPropertyName("connection_state")] ClientMcpConnectionStateSnapshot ConnectionState,
    [property: JsonPropertyName("selected_channel_id")] string? SelectedChannelId,
    [property: JsonPropertyName("identity")] string? Identity,
    [property: JsonPropertyName("is_muted")] bool IsMuted,
    [property: JsonPropertyName("is_deafened")] bool IsDeafened,
    [property: JsonPropertyName("transmit_mode")] string TransmitMode,
    [property: JsonPropertyName("is_transmitting")] bool IsTransmitting,
    [property: JsonPropertyName("channel_count")] int ChannelCount,
    [property: JsonPropertyName("participant_count")] int ParticipantCount,
    [property: JsonPropertyName("chat_count")] int ChatCount,
    [property: JsonPropertyName("bookmark_count")] int BookmarkCount,
    [property: JsonPropertyName("event_count")] int EventCount,
    [property: JsonPropertyName("dm_count")] int DmCount,
    [property: JsonPropertyName("total_unread_count")] int TotalUnreadCount,
    [property: JsonPropertyName("total_unread_mention_count")] int TotalUnreadMentionCount,
    [property: JsonPropertyName("loopback_mode")] string LoopbackMode,
    [property: JsonPropertyName("stage_layout_mode")] string StageLayoutMode,
    [property: JsonPropertyName("voice_ai_tier")] string VoiceAiTier);

/// <summary>
/// Managed wrapper around the shared Rust <c>mumbo_core_mcp_*</c> C-ABI debug bridge
/// for Windows WinUI 3 developer builds and offline AI-agent testing.
/// </summary>
public sealed class MumboClientMcpBridge : IDisposable
{
    private static readonly JsonSerializerOptions SnapshotJsonOptions = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
    };

    private readonly string _platform;
    private nint _handle;
    private bool _disposed;

    public MumboClientMcpBridge(string platform = "windows")
    {
        _platform = NormalizePlatform(platform);
        _handle = MumboCoreNative.CreateMcpHandle(platform);
        if (_handle == nint.Zero)
        {
            throw new InvalidOperationException("Failed to initialize mumbo-core MCP debug bridge handle.");
        }
    }

    /// <summary>Normalized platform label registered with the native bridge handle.</summary>
    public string Platform => _platform;

    /// <summary>
    /// Dispatches a JSON-RPC 2.0 MCP message against the native Rust bridge.
    /// Returns <see langword="null"/> for notifications that require no response.
    /// </summary>
    public string? HandleJson(string requestJson)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        return MumboCoreNative.HandleMcpJson(_handle, requestJson);
    }

    /// <summary>
    /// Builds a strictly redacted canonical v2 state snapshot reflecting <paramref name="store"/>
    /// for this bridge's platform label.
    /// </summary>
    public ClientMcpSanitizedSnapshot BuildSanitizedSnapshot(
        MumboSessionStore store,
        VoiceEnhancementTier voiceAiTier = VoiceEnhancementTier.Off,
        int eventCount = 0)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        return BuildSanitizedSnapshot(store, _platform, voiceAiTier, eventCount);
    }

    /// <summary>
    /// Serializes a strictly redacted canonical v2 state snapshot reflecting <paramref name="store"/>
    /// as JSON matching <c>client_get_state</c> and <c>mumbo-client://state</c>.
    /// </summary>
    public string BuildSanitizedSnapshotJson(
        MumboSessionStore store,
        VoiceEnhancementTier voiceAiTier = VoiceEnhancementTier.Off,
        int eventCount = 0)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        return BuildSanitizedSnapshotJson(store, _platform, voiceAiTier, eventCount);
    }

    /// <summary>
    /// Builds a strictly redacted canonical v2 state snapshot from <paramref name="store"/>
    /// without exposing JWTs, join tokens, passwords, WHIP stream keys, ingest URLs, or message bodies.
    /// </summary>
    public static ClientMcpSanitizedSnapshot BuildSanitizedSnapshot(
        MumboSessionStore store,
        string platform = "windows",
        VoiceEnhancementTier voiceAiTier = VoiceEnhancementTier.Off,
        int eventCount = 0)
    {
        ArgumentNullException.ThrowIfNull(store);

        bool isDeafened = store.IsDeafened;
        bool isMuted = store.IsMuted || isDeafened;
        int channelCount = store.Channels.Count;
        int chatCount = 0;
        foreach (Channel channel in store.Channels)
        {
            chatCount += store.GetChatMessages(channel.Id).Count;
        }

        int dmCount = CountDirectMessages(store);
        int channelUnread = SumNonNegative(store.GetChannelUnreadCountsSnapshot().Values);
        int totalUnreadCount = channelUnread + Math.Max(0, store.TotalDirectUnreadCount);
        int totalUnreadMentionCount = SumNonNegative(store.GetChannelMentionUnreadCountsSnapshot().Values);

        return new ClientMcpSanitizedSnapshot(
            Platform: NormalizePlatform(platform),
            ServerUrl: SanitizeServerUrl(store.ActiveBookmark?.BaseUrl),
            ConnectionState: MapConnectionState(store),
            SelectedChannelId: string.IsNullOrWhiteSpace(store.SelectedChannelId)
                ? null
                : store.SelectedChannelId,
            Identity: string.IsNullOrWhiteSpace(store.ActiveBookmark?.Identity)
                ? null
                : store.ActiveBookmark.Identity,
            IsMuted: isMuted,
            IsDeafened: isDeafened,
            TransmitMode: store.TransmitMode == TransmitMode.PushToTalk ? "ptt" : "vad",
            IsTransmitting: store.IsTransmitting,
            ChannelCount: channelCount,
            ParticipantCount: store.Participants.Count,
            ChatCount: chatCount,
            BookmarkCount: store.Bookmarks.Count,
            EventCount: Math.Max(0, eventCount),
            DmCount: dmCount,
            TotalUnreadCount: totalUnreadCount,
            TotalUnreadMentionCount: totalUnreadMentionCount,
            LoopbackMode: MapLoopbackMode(store.LoopbackMode),
            StageLayoutMode: DeriveStageLayoutMode(store),
            VoiceAiTier: MapVoiceAiTier(voiceAiTier));
    }

    /// <summary>
    /// Serializes a strictly redacted canonical v2 state snapshot from <paramref name="store"/>
    /// to JSON matching <c>client_get_state</c> and <c>mumbo-client://state</c>.
    /// </summary>
    public static string BuildSanitizedSnapshotJson(
        MumboSessionStore store,
        string platform = "windows",
        VoiceEnhancementTier voiceAiTier = VoiceEnhancementTier.Off,
        int eventCount = 0)
    {
        ClientMcpSanitizedSnapshot snapshot = BuildSanitizedSnapshot(store, platform, voiceAiTier, eventCount);
        return JsonSerializer.Serialize(snapshot, SnapshotJsonOptions);
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        if (_handle != nint.Zero)
        {
            MumboCoreNative.DestroyMcpHandle(_handle);
            _handle = nint.Zero;
        }
    }

    private static string NormalizePlatform(string? platform) =>
        string.IsNullOrWhiteSpace(platform) ? "desktop" : platform.Trim();

    private static ClientMcpConnectionStateSnapshot MapConnectionState(MumboSessionStore store)
    {
        string roomName = store.ActiveChannel?.RoomName ?? string.Empty;
        return store.VoiceState switch
        {
            VoiceConnectionState.Connected => new ClientMcpConnectionStateSnapshot("connected", roomName),
            VoiceConnectionState.Connecting or VoiceConnectionState.Reconnecting =>
                new ClientMcpConnectionStateSnapshot("connecting", roomName),
            _ => new ClientMcpConnectionStateSnapshot("disconnected"),
        };
    }

    private static int CountDirectMessages(MumboSessionStore store)
    {
        int total = 0;
        foreach (DirectConversation conversation in store.GetDirectConversationsSnapshot())
        {
            if (string.IsNullOrWhiteSpace(conversation.PeerIdentity))
            {
                continue;
            }

            int cachedCount = store.GetDirectMessages(conversation.PeerIdentity).Count;
            if (cachedCount > 0)
            {
                total += cachedCount;
            }
            else if (!store.IsIdentityIgnored(conversation.PeerIdentity))
            {
                total += 1;
            }
        }

        return total;
    }

    private static int SumNonNegative(IEnumerable<int> values)
    {
        int total = 0;
        foreach (int value in values)
        {
            if (value > 0)
            {
                total += value;
            }
        }

        return total;
    }

    private static string MapLoopbackMode(LoopbackMode mode) => mode switch
    {
        LoopbackMode.Local => "local",
        LoopbackMode.Server => "server",
        _ => "off",
    };

    private static string DeriveStageLayoutMode(MumboSessionStore store)
    {
        if (!string.IsNullOrWhiteSpace(store.WatchedStreamId))
        {
            return "spotlight";
        }

        string? channelId = store.ActiveChannelId ?? store.SelectedChannelId;
        if (store.GetLiveStreamCountForChannel(channelId) > 0)
        {
            return "grid";
        }

        return "hidden";
    }

    private static string MapVoiceAiTier(VoiceEnhancementTier tier) => tier switch
    {
        VoiceEnhancementTier.Standard => "standard",
        VoiceEnhancementTier.StudioAi => "enhanced",
        VoiceEnhancementTier.VoiceLockBvc or VoiceEnhancementTier.VoiceIsolationProTse => "ultra",
        _ => "off",
    };

    private static string? SanitizeServerUrl(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return null;
        }

        if (!Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out Uri? uri))
        {
            return null;
        }

        if (uri.Scheme is not ("http" or "https" or "ws" or "wss"))
        {
            return null;
        }

        string basePart = uri.GetComponents(
            UriComponents.SchemeAndServer | UriComponents.Path,
            UriFormat.UriEscaped);
        return basePart.TrimEnd('/');
    }
}
