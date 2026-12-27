using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.VoiceAi;

namespace Mumbo.Core.Serialization;

/// <summary>
/// Compile-time JSON metadata for every type the client reads or writes, so that the
/// published app can be trimmed. A type that is missing here throws
/// <see cref="NotSupportedException"/> on first use; the trim analyzer reports calls
/// that bypass this context.
/// </summary>
/// <remarks>Metadata only: naming, indentation and converters stay on the caller's options.</remarks>
[JsonSourceGenerationOptions(GenerationMode = JsonSourceGenerationMode.Metadata)]
// Control plane requests and responses (MumboApiClient)
[JsonSerializable(typeof(AdminBan))]
[JsonSerializable(typeof(AdminBanListResponse))]
[JsonSerializable(typeof(AdminCreateBanRequest))]
[JsonSerializable(typeof(AdminDeafenRequest))]
[JsonSerializable(typeof(AdminKickRequest))]
[JsonSerializable(typeof(AdminLoginRequest))]
[JsonSerializable(typeof(AdminModerationResponse))]
[JsonSerializable(typeof(AdminMoveRequest))]
[JsonSerializable(typeof(AdminMuteRequest))]
[JsonSerializable(typeof(AdminResetUserBioRequest))]
[JsonSerializable(typeof(AdminResetUserBioResponse))]
[JsonSerializable(typeof(AdminRoomParticipantsResponse))]
[JsonSerializable(typeof(AdminRoomsResponse))]
[JsonSerializable(typeof(AdminSessionResponse))]
[JsonSerializable(typeof(AdminUpdateBanRequest))]
[JsonSerializable(typeof(ApiErrorEnvelope))]
[JsonSerializable(typeof(AttachmentResponse))]
[JsonSerializable(typeof(AvatarUploadResponse))]
[JsonSerializable(typeof(Channel))]
[JsonSerializable(typeof(ChannelLiveResponse))]
[JsonSerializable(typeof(ChannelReadCursorsResponse))]
[JsonSerializable(typeof(ChannelRoleOverridesResponse))]
[JsonSerializable(typeof(ChannelsResponse))]
[JsonSerializable(typeof(CreateChannelRequest))]
[JsonSerializable(typeof(CreateLoopbackSessionRequest))]
[JsonSerializable(typeof(CreateMessageRequest))]
[JsonSerializable(typeof(CreateRbacRoleRequest))]
[JsonSerializable(typeof(CreateRegisteredUserRequest))]
[JsonSerializable(typeof(CreateWhipIngressRequest))]
[JsonSerializable(typeof(CreateWhipIngressResponse))]
[JsonSerializable(typeof(DeleteRbacRoleResponse))]
[JsonSerializable(typeof(DeleteRegisteredUserResponse))]
[JsonSerializable(typeof(DeleteWhipIngressResponse))]
[JsonSerializable(typeof(DirectConversationListResponse))]
[JsonSerializable(typeof(DirectMessageListResponse))]
[JsonSerializable(typeof(DirectReadCursorResponse))]
[JsonSerializable(typeof(HealthResponse))]
[JsonSerializable(typeof(JoinTokenRequest))]
[JsonSerializable(typeof(JoinTokenResponse))]
[JsonSerializable(typeof(LoopbackSessionResponse))]
[JsonSerializable(typeof(MessageListResponse))]
[JsonSerializable(typeof(MessageMutationResponse))]
[JsonSerializable(typeof(MoveChannelParticipantRequest))]
[JsonSerializable(typeof(MoveChannelParticipantResponse))]
[JsonSerializable(typeof(PresenceResponse))]
[JsonSerializable(typeof(PutChannelRoleOverridesRequest))]
[JsonSerializable(typeof(PutChannelRoleOverridesResponse))]
[JsonSerializable(typeof(RbacRole))]
[JsonSerializable(typeof(RbacRoleListResponse))]
[JsonSerializable(typeof(RbacRoleMutationResponse))]
[JsonSerializable(typeof(ReadCursor))]
[JsonSerializable(typeof(RegisteredUser))]
[JsonSerializable(typeof(RegisteredUserListResponse))]
[JsonSerializable(typeof(RegisteredUserMutationResponse))]
[JsonSerializable(typeof(ServerEvent))]
[JsonSerializable(typeof(ServerInfo))]
[JsonSerializable(typeof(SetReadCursorRequest))]
[JsonSerializable(typeof(SetTypingRequest))]
[JsonSerializable(typeof(TypingStatusResponse))]
[JsonSerializable(typeof(UpdateRbacRoleRequest))]
[JsonSerializable(typeof(UpdateRegisteredUserRequest))]
[JsonSerializable(typeof(UpdateUserProfileRequest))]
[JsonSerializable(typeof(UserProfile))]
// Native library payloads
[JsonSerializable(typeof(List<ChannelNode>))]
[JsonSerializable(typeof(List<FlatChannelEntry>))]
[JsonSerializable(typeof(ChannelSwitchStatus))]
[JsonSerializable(typeof(LiveTracksSnapshot))]
[JsonSerializable(typeof(NativeConnectPayload))]
[JsonSerializable(typeof(NativeLoopbackPayload))]
[JsonSerializable(typeof(ScreenSharePresetOptions))]
[JsonSerializable(typeof(DraggedParticipantPayload))]
[JsonSerializable(typeof(List<NativeVoiceAiBackend.NativeModelStatusDto>))]
[JsonSerializable(typeof(NativeVoiceAiBackend.NativeModelStatusDto))]
// Local preference files
[JsonSerializable(typeof(AudioAppearancePreferences))]
[JsonSerializable(typeof(AudioPluginRackState))]
[JsonSerializable(typeof(SocialListPreferences))]
[JsonSerializable(typeof(VoiceAiPreferenceStore.PersistedDto))]
internal sealed partial class MumboJsonContext : JsonSerializerContext;

public static class JsonSerializerOptionsExtensions
{
    /// <summary>Returns the registered metadata for <typeparamref name="T"/> under these options.</summary>
    public static JsonTypeInfo<T> TypeInfo<T>(this JsonSerializerOptions options)
    {
        ArgumentNullException.ThrowIfNull(options);
        return (JsonTypeInfo<T>)options.GetTypeInfo(typeof(T));
    }
}
