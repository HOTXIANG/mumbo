using System.Text.Json.Serialization;

namespace Mumbo.Core.Models;

/// <summary>Response payload from GET /healthz.</summary>
public sealed record HealthResponse(
    [property: JsonPropertyName("status")] string Status);

/// <summary>Response payload from GET /api/v1/server.</summary>
public sealed record ServerInfo(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("protocol_version")] string ProtocolVersion,
    [property: JsonPropertyName("livekit_url")] string LiveKitUrl,
    [property: JsonPropertyName("root_channel_id")] string RootChannelId,
    [property: JsonPropertyName("channel_count")] int ChannelCount);

/// <summary>Channel model matching protocol/openapi.yaml and core/mumbo-core.</summary>
public sealed record Channel(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("parent_id")] string? ParentId,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("description")] string Description,
    [property: JsonPropertyName("position")] int Position,
    [property: JsonPropertyName("max_users")] int MaxUsers,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled = false,
    [property: JsonPropertyName("e2ee_mode")] string E2eeMode = "none",
    [property: JsonPropertyName("allow_screen_share")] bool AllowScreenShare = false,
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false);

/// <summary>Response payload from GET /api/v1/channels.</summary>
public sealed record ChannelsResponse(
    [property: JsonPropertyName("channels")] IReadOnlyList<Channel> Channels);

/// <summary>Active participant presence entry from GET /api/v1/presence matching protocol/openapi.yaml.</summary>
public sealed record PresenceParticipant(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("is_muted")] bool IsMuted,
    [property: JsonPropertyName("joined_at")] string JoinedAt,
    [property: JsonPropertyName("metadata")] string? Metadata = null,
    [property: JsonPropertyName("attributes")] IReadOnlyDictionary<string, string>? Attributes = null,
    [property: JsonPropertyName("hidden")] bool? Hidden = null,
    [property: JsonPropertyName("agent")] bool? Agent = null,
    [property: JsonPropertyName("recorder")] bool? Recorder = null);

/// <summary>Response payload from GET /api/v1/presence.</summary>
public sealed record PresenceResponse(
    [property: JsonPropertyName("participants")] IReadOnlyList<PresenceParticipant> Participants);

/// <summary>Public Server-Sent Event payload streamed from GET /api/v1/events.</summary>
public sealed record ServerEvent(
    [property: JsonPropertyName("id")] ulong? Id = null,
    [property: JsonPropertyName("timestamp")] string? Timestamp = null,
    [property: JsonPropertyName("type")] string Type = "",
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("room_name")] string? RoomName = null,
    [property: JsonPropertyName("identity")] string? Identity = null,
    [property: JsonPropertyName("action")] string? Action = null,
    [property: JsonPropertyName("channel")] Channel? Channel = null,
    [property: JsonPropertyName("participants")] IReadOnlyList<PresenceParticipant>? Participants = null,
    [property: JsonPropertyName("reason")] string? Reason = null,
    [property: JsonPropertyName("dropped")] ulong? Dropped = null);
/// <summary>Request payload for POST /api/v1/channels.</summary>
public sealed record CreateChannelRequest(
    [property: JsonPropertyName("parent_id")] string ParentId,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("description")] string Description = "",
    [property: JsonPropertyName("position")] int Position = 0,
    [property: JsonPropertyName("max_users")] int MaxUsers = 0,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled = false,
    [property: JsonPropertyName("e2ee_mode")] string E2eeMode = "none",
    [property: JsonPropertyName("allow_screen_share")] bool AllowScreenShare = false,
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false);

/// <summary>Request payload for POST /api/v1/channels/{id}/token.</summary>
public sealed record JoinTokenRequest(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName = "",
    [property: JsonPropertyName("metadata")] string Metadata = "");

/// <summary>Response payload from POST /api/v1/channels/{id}/token.</summary>
public sealed record JoinTokenResponse(
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("token")] string Token,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("expires_at")] string ExpiresAt,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled = false,
    [property: JsonPropertyName("e2ee_mode")] string E2eeMode = "none",
    [property: JsonPropertyName("allow_screen_share")] bool AllowScreenShare = false,
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false);

/// <summary>Error detail inside <see cref="ApiErrorEnvelope"/>.</summary>
public sealed record ApiErrorDetail(
    [property: JsonPropertyName("code")] string Code,
    [property: JsonPropertyName("message")] string Message);

/// <summary>Standard control-plane error envelope.</summary>
public sealed record ApiErrorEnvelope(
    [property: JsonPropertyName("error")] ApiErrorDetail Error);

/// <summary>Recursive channel tree node returned by mumbo_core_build_channel_tree_json.</summary>
public sealed record ChannelNode(
    [property: JsonPropertyName("channel")] Channel Channel,
    [property: JsonPropertyName("children")] IReadOnlyList<ChannelNode> Children);

/// <summary>Flattened channel entry paired with its tree depth (0 for root-level nodes).</summary>
public sealed record FlatChannelEntry(
    [property: JsonPropertyName("channel")] Channel Channel,
    [property: JsonPropertyName("depth")] int Depth);

/// <summary>Saved Mumbo server bookmark persisted locally on Windows.</summary>
public sealed record ServerBookmark(
    string Id,
    string Name,
    string BaseUrl,
    string Identity,
    string DisplayName)
{
    public static ServerBookmark CreateDefault() =>
        new(
            Id: "local-dev",
            Name: "Local Dev Server",
            BaseUrl: "http://127.0.0.1:8080",
            Identity: Environment.UserName,
            DisplayName: Environment.UserName);
}

/// <summary>Voice participant state surfaced by <see cref="Services.IVoiceTransport"/>.</summary>
public sealed record ParticipantState(
    string Identity,
    string DisplayName,
    bool IsSpeaking,
    bool IsMuted,
    bool IsDeafened,
    bool IsLocal,
    float AudioLevel = 0f);

/// <summary>Voice transmission mode.</summary>
public enum TransmitMode
{
    VoiceActivity = 0,
    PushToTalk = 1,
}

/// <summary>Voice transport connection lifecycle state.</summary>
public enum VoiceConnectionState
{
    Disconnected = 0,
    Connecting = 1,
    Connected = 2,
    Reconnecting = 3,
}

/// <summary>Severity for transient toast notifications.</summary>
public enum ToastSeverity
{
    Info = 0,
    Success = 1,
    Warning = 2,
    Error = 3,
}

/// <summary>Transient user-facing status message.</summary>
public sealed record ToastMessage(
    string Title,
    string Message,
    ToastSeverity Severity);

/// <summary>Direction of an audio device matching <c>mumbo-voice</c> <c>AudioDeviceKind</c>.</summary>
public enum AudioDeviceKind
{
    Input = 0,
    Output = 1,
}

/// <summary>Descriptor for an available audio input or output device.</summary>
public sealed record AudioDeviceInfo(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("index")] int Index = 0,
    [property: JsonPropertyName("is_default")] bool IsDefault = false);

/// <summary>Enumerated audio input/output devices and active selections from <c>mumbo-voice</c>.</summary>
public sealed record AudioDeviceList(
    [property: JsonPropertyName("inputs")] IReadOnlyList<AudioDeviceInfo> Inputs,
    [property: JsonPropertyName("outputs")] IReadOnlyList<AudioDeviceInfo> Outputs,
    [property: JsonPropertyName("selected_input_id")] string? SelectedInputId = null,
    [property: JsonPropertyName("selected_output_id")] string? SelectedOutputId = null)
{
    public static AudioDeviceList Empty { get; } = new([], []);
}

/// <summary>Persisted user preferences for audio input/output devices.</summary>
public sealed record AudioDevicePreferences(
    [property: JsonPropertyName("input_device_id")] string? InputDeviceId = null,
    [property: JsonPropertyName("output_device_id")] string? OutputDeviceId = null);
