using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class LiveStageAndWhipTests
{
    private const string BaseUrl = "http://127.0.0.1:8080";
    private const string LiveKitUrl = "ws://127.0.0.1:7880";
    private const string JoinJwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhbGljZSJ9.sig_live_test";
    private const string SecretStreamKey = "whip_secret_key_never_persist_123456";
    private const string SecretWhipUrl = "https://whip.demo.local/w/ingress_abc";

    [Fact]
    public void MumboVoiceNative_StatusConstants_MatchHeaderContract()
    {
        Assert.Equal(0, MumboVoiceNative.StatusOk);
        Assert.Equal(1, MumboVoiceNative.StatusNoFrame);
        Assert.Equal(-8, MumboVoiceNative.ErrLimit);
        Assert.Equal(-9, MumboVoiceNative.ErrBufferTooSmall);
    }

    [Fact]
    public void LiveStreamDtos_NeverExposeStreamKeyOrWhipUrl()
    {
        string[] liveStreamProps = typeof(LiveStream).GetProperties().Select(p => p.Name).ToArray();
        Assert.DoesNotContain("StreamKey", liveStreamProps);
        Assert.DoesNotContain("WhipUrl", liveStreamProps);

        string[] channelLiveProps = typeof(ChannelLiveResponse).GetProperties().Select(p => p.Name).ToArray();
        Assert.DoesNotContain("StreamKey", channelLiveProps);
        Assert.DoesNotContain("WhipUrl", channelLiveProps);

        var whipReq = new CreateWhipIngressRequest(Title: "OBS", Preset: "bypass", Password: "super-secret-password");
        Assert.DoesNotContain("super-secret-password", whipReq.ToString());

        var whipResp = MakeWhipResponse("ing_1", "ch-a");
        string redacted = whipResp.ToString();
        Assert.DoesNotContain(SecretStreamKey, redacted);
        Assert.DoesNotContain(SecretWhipUrl, redacted);
    }

    [Fact]
    public void LiveTracksSnapshot_ParsesExactRustSchemaVerbatim()
    {
        const string json = """
        {
          "max_concurrent_streams": 2,
          "subscribed_video_count": 1,
          "default_screen_audio_volume": 0.75,
          "local_screen_share": {
            "enabled": true,
            "preset": "1080p60",
            "width": 1920,
            "height": 1080,
            "fps": 60,
            "max_bitrate_bps": 6000000,
            "track_sid": "TR_LOCAL_1",
            "last_error": null
          },
          "video_tracks": [
            {
              "track_sid": "TR_VID_1",
              "participant_identity": "bob",
              "participant_name": "Bob",
              "source": "screen_share",
              "origin": "client_screen_share",
              "subscribed": true,
              "muted": false,
              "width": 1280,
              "height": 720,
              "simulcasted": true,
              "has_frame": true,
              "last_timestamp_us": 4200000,
              "dropped_frames": 3,
              "paired_audio_track_sid": "TR_AUD_1",
              "screen_audio_volume": 0.5
            }
          ],
          "screen_audio_tracks": [
            {
              "track_sid": "TR_AUD_1",
              "participant_identity": "bob",
              "source": "screen_share_audio",
              "volume": 0.5,
              "muted": false,
              "effective_enabled": true,
              "volume_backend": "hard_mute_and_software_gain_pending"
            }
          ]
        }
        """;

        Assert.True(LiveTracksSnapshot.TryParseJson(json, out LiveTracksSnapshot? snap));
        Assert.NotNull(snap);
        Assert.Equal(2, snap.MaxConcurrentStreams);
        Assert.Equal(1, snap.SubscribedVideoCount);
        Assert.Equal(0.75f, snap.DefaultScreenAudioVolume, 3);
        Assert.True(snap.LocalScreenShare.Enabled);
        Assert.Equal("1080p60", snap.LocalScreenShare.Preset);
        Assert.Equal(6_000_000UL, snap.LocalScreenShare.MaxBitrateBps);
        Assert.Equal("TR_LOCAL_1", snap.LocalScreenShare.TrackSid);

        LiveVideoTrackSnapshot video = Assert.Single(snap.VideoTracks);
        Assert.Equal("TR_VID_1", video.TrackSid);
        Assert.Equal("client_screen_share", video.Origin);
        Assert.True(video.Simulcasted);
        Assert.Equal(3UL, video.DroppedFrames);
        Assert.Equal("TR_AUD_1", video.PairedAudioTrackSid);

        LiveScreenAudioTrackSnapshot audio = Assert.Single(snap.ScreenAudioTracks);
        Assert.Equal("hard_mute_and_software_gain_pending", audio.VolumeBackend);
        Assert.True(audio.EffectiveEnabled);
    }

    [Fact]
    public void VideoFrameSwizzle_ConvertsRgbaToBgraWithStride()
    {
        // 2x2 image with stride 12 (8 bytes pixels + 4 bytes padding per row)
        byte[] rgba =
        [
            255, 0, 0, 255,    0, 255, 0, 128,   0xAA, 0xAA, 0xAA, 0xAA,
            0, 0, 255, 255,    10, 20, 30, 40,   0xBB, 0xBB, 0xBB, 0xBB,
        ];
        byte[] bgra = new byte[2 * 2 * 4];

        int written = VideoFrameSwizzle.RgbaToBgra(rgba, bgra, width: 2, height: 2, sourceStride: 12);
        Assert.Equal(16, written);
        Assert.Equal(new byte[]
        {
            0, 0, 255, 255,    0, 255, 0, 128,
            255, 0, 0, 255,    30, 20, 10, 40,
        }, bgra);
    }

    [Fact]
    public async Task NativeVoiceTransport_HandlesNoFrameLimitAndBufferTooSmallAndMissingEntryPoint()
    {
        int subscribeCalls = 0;
        var subscribed = new HashSet<string>(StringComparer.Ordinal);
        using var transport = new NativeVoiceTransport(
            handle: new nint(1234),
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            liveTracksJsonNative: _ => """{"max_concurrent_streams":2,"subscribed_video_count":1,"default_screen_audio_volume":1.0,"local_screen_share":{"enabled":false,"preset":"720p30","width":1280,"height":720,"fps":30,"max_bitrate_bps":2500000,"track_sid":null,"last_error":null},"video_tracks":[],"screen_audio_tracks":[]}""",
            setVideoTrackSubscribedNative: (_, sid, sub) =>
            {
                subscribeCalls++;
                if (sub)
                {
                    if (!subscribed.Contains(sid) && subscribed.Count >= 2)
                    {
                        return MumboVoiceNative.ErrLimit;
                    }

                    subscribed.Add(sid);
                }
                else
                {
                    subscribed.Remove(sid);
                }

                return MumboVoiceNative.StatusOk;
            },
            pollVideoFrameRgbaNative: (nint _, string sid, Span<byte> dst, out uint w, out uint h, out uint s, out long ts) =>
            {
                if (sid == "TR_NO_FRAME")
                {
                    w = 0; h = 0; s = 0; ts = 0;
                    return MumboVoiceNative.StatusNoFrame;
                }

                w = 4; h = 2; s = 16; ts = 99;
                if (dst.Length < 32)
                {
                    return MumboVoiceNative.ErrBufferTooSmall;
                }

                dst[..32].Fill(0x7F);
                return MumboVoiceNative.StatusOk;
            },
            setScreenAudioVolumeNative: (_, _, vol) => vol >= 0f && vol <= 1f ? 0 : -6,
            setScreenShareEnabledNative: (_, _, _) => 0);

        LiveTracksSnapshot? snap = transport.GetLiveTracksSnapshot();
        Assert.NotNull(snap);
        Assert.Equal(2, snap.MaxConcurrentStreams);

        Assert.Equal(MumboVoiceNative.StatusOk, await transport.SetVideoTrackSubscribedAsync("TR_1", true));
        Assert.Equal(MumboVoiceNative.StatusOk, await transport.SetVideoTrackSubscribedAsync("TR_2", true));
        Assert.Equal(MumboVoiceNative.ErrLimit, await transport.SetVideoTrackSubscribedAsync("TR_3", true));
        Assert.Equal(3, subscribeCalls);

        Assert.Equal(
            VideoFramePollStatus.NoFrame,
            transport.TryPollVideoFrameRgba("TR_NO_FRAME", new byte[64], out _));

        byte[] small = new byte[8];
        Assert.Equal(
            VideoFramePollStatus.BufferTooSmall,
            transport.TryPollVideoFrameRgba("TR_FRAME", small, out VideoFrameMetadata smallMeta));
        Assert.Equal(4u, smallMeta.Width);
        Assert.Equal(2u, smallMeta.Height);
        Assert.Equal(16u, smallMeta.Stride);
        Assert.Equal(32UL, smallMeta.RequiredByteCount);

        byte[] exact = new byte[32];
        Assert.Equal(
            VideoFramePollStatus.Ok,
            transport.TryPollVideoFrameRgba("TR_FRAME", exact, out VideoFrameMetadata okMeta));
        Assert.Equal(99L, okMeta.TimestampUs);
        Assert.Equal(0x7F, exact[0]);

        Assert.Equal(MumboVoiceNative.StatusOk, await transport.SetScreenAudioVolumeAsync(null, float.NaN));
        Assert.Equal(MumboVoiceNative.StatusOk, await transport.SetScreenShareEnabledAsync(true, new ScreenSharePresetOptions("1080p60", true)));

        // Missing entry point degrades safely instead of crashing.
        using var legacyTransport = new NativeVoiceTransport(
            handle: new nint(5678),
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            liveTracksJsonNative: _ => throw new EntryPointNotFoundException("mumbo_voice_live_tracks_json"));
        Assert.NotNull(legacyTransport.GetLiveTracksSnapshot());
        Assert.Equal(MumboVoiceNative.ErrTransport, await legacyTransport.SetVideoTrackSubscribedAsync("TR_1", true));
    }

    [Fact]
    public async Task ApiClient_LiveAndWhipEndpoints_UseExactRoutesAndRedactSecrets()
    {
        string? capturedCreateAuth = null;
        string? capturedCreateBody = null;
        string? capturedDeletePath = null;
        string? capturedDeleteAuth = null;

        var handler = new DelegateHttpMessageHandler(async (req, _) =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (req.Method == HttpMethod.Get && path == "/api/v1/channels/ch-a/live")
            {
                return JsonOk(new ChannelLiveResponse(
                    ChannelId: "ch-a",
                    RoomName: "mumbo-a",
                    E2eeEnabled: false,
                    WhipAvailable: true,
                    MaxConcurrentStreams: 2,
                    ActiveCount: 1,
                    Streams: [MakeStream("st-1", "ch-a", "TR_1", "whip")]));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/channels/ch-a/live/whip")
            {
                capturedCreateAuth = req.Headers.Authorization?.ToString();
                capturedCreateBody = req.Content is null ? null : await req.Content.ReadAsStringAsync();
                return JsonStatus(HttpStatusCode.Created, MakeWhipResponse("ing_123", "ch-a"));
            }

            if (req.Method == HttpMethod.Delete && path == "/api/v1/channels/ch-a/live/whip/ing_123")
            {
                capturedDeletePath = path;
                capturedDeleteAuth = req.Headers.Authorization?.ToString();
                return JsonOk(new DeleteWhipIngressResponse("ing_123", "ch-a", "mumbo-a", true));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/channels/ch-e2ee/live/whip")
            {
                return JsonStatus(
                    HttpStatusCode.Conflict,
                    new ApiErrorEnvelope(new ApiErrorDetail("e2ee_ingress_forbidden", $"Denied {JoinJwt} pw=my-pw")));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient(BaseUrl, http);

        ChannelLiveResponse live = await client.GetChannelLiveStreamsAsync("ch-a");
        Assert.Equal("ch-a", live.ChannelId);
        Assert.True(live.WhipAvailable);
        Assert.Single(live.Streams);

        CreateWhipIngressResponse created = await client.CreateWhipIngressAsync(
            "ch-a",
            JoinJwt,
            new CreateWhipIngressRequest(Title: "Studio Feed", Preset: "bypass", Password: "pw1"));
        Assert.Equal($"Bearer {JoinJwt}", capturedCreateAuth);
        Assert.NotNull(capturedCreateBody);
        Assert.Contains("\"title\":\"Studio Feed\"", capturedCreateBody);
        Assert.Contains("\"preset\":\"bypass\"", capturedCreateBody);
        Assert.Equal("ing_123", created.IngressId);

        DeleteWhipIngressResponse deleted = await client.DeleteWhipIngressAsync("ch-a", JoinJwt, "ing_123");
        Assert.Equal("/api/v1/channels/ch-a/live/whip/ing_123", capturedDeletePath);
        Assert.Equal($"Bearer {JoinJwt}", capturedDeleteAuth);
        Assert.True(deleted.Deleted);

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.CreateWhipIngressAsync("ch-e2ee", JoinJwt, new CreateWhipIngressRequest(Password: "my-pw")));
        Assert.Equal("e2ee_ingress_forbidden", ex.ErrorCode);
        Assert.DoesNotContain(JoinJwt, ex.Message);
        Assert.DoesNotContain("my-pw", ex.Message);
    }

    [Fact]
    public void SseEvents_LiveStreamLifecycle_DeserializesCorrectly()
    {
        var data = new List<string>
        {
            """{"id":10,"timestamp":"2026-12-25T16:00:00Z","type":"live_stream_started","channel_id":"ch-a","live_stream":{"stream_id":"st-1","channel_id":"ch-a","room_name":"mumbo-a","source":"whip","participant_identity":"whip-1","status":"live","has_audio":true,"has_video":true,"track_sid":"TR_1","title":"OBS Feed"}}""",
        };

        Assert.True(MumboApiClient.TryBuildServerEvent("live_stream_started", "10", data, out ServerEvent? ev));
        Assert.NotNull(ev);
        Assert.Equal("live_stream_started", ev.Type);
        Assert.NotNull(ev.LiveStream);
        Assert.Equal("st-1", ev.LiveStream.StreamId);
        Assert.Equal("TR_1", ev.LiveStream.TrackSid);
        Assert.True(ev.LiveStream.IsWhip);
    }

    [Fact]
    public async Task SessionStore_OnDemandWatchCapAndIndependentAudioAndErrorMapping()
    {
        var transport = new MockVoiceTransport();
        var handler = CreateStandardHandler(channels:
        [
            new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-01-01T00:00:00Z"),
            new Channel("ch-a", "root", "Studio A", "", 1, 0, "mumbo-a", "2026-01-01T00:00:00Z", AllowScreenShare: true),
            new Channel("ch-b", "root", "Lobby B", "", 2, 0, "mumbo-b", "2026-01-01T00:00:00Z", E2eeEnabled: true, E2eeMode: "shared_key", AllowScreenShare: true),
        ], liveStreams: new Dictionary<string, IReadOnlyList<LiveStream>>
        {
            ["ch-a"] =
            [
                MakeStream("st-1", "ch-a", "TR_1", "screen_share"),
                MakeStream("st-2", "ch-a", "TR_2", "whip"),
                MakeStream("st-3", "ch-a", "TR_3", "whip"),
            ],
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");
        await session.RefreshChannelLiveStreamsAsync("ch-a");

        // On-demand default: entering channel does NOT auto-subscribe video.
        Assert.False(session.AutoWatchLive);
        Assert.Empty(session.SubscribedStreamIds);
        Assert.Equal(3, session.GetLiveStreamCountForChannel("ch-a"));

        // Watch up to 2 concurrent streams; 3rd is rejected cleanly.
        Assert.True(await session.WatchStreamAsync("TR_1"));
        Assert.True(await session.WatchStreamAsync("TR_2"));
        Assert.Equal("TR_2", session.WatchedStreamId);
        Assert.False(await session.WatchStreamAsync("TR_3"));
        Assert.Equal(2, session.SubscribedStreamIds.Count);

        session.FocusWatchedStream("TR_1");
        Assert.Equal("TR_1", session.WatchedStreamId);

        // Independent screen audio volume clamped cleanly without muting voice.
        Assert.Equal(0, await session.SetStreamAudioVolumeAsync("TR_AUD_1", 0.35f));
        Assert.Equal(0.35f, session.GetStreamAudioVolume("TR_AUD_1"), 3);
        Assert.Equal(0, await session.SetStreamAudioVolumeAsync("TR_AUD_1", float.NaN));
        Assert.Equal(1.0f, session.GetStreamAudioVolume("TR_AUD_1"), 3);
        Assert.False(session.IsMuted);
        Assert.Equal(
            LiveStageConstants.HardMuteAndSoftwareGainPendingBackend,
            session.GetScreenAudioVolumeBackend("TR_AUD_1"));

        await session.StopWatchingStreamAsync("TR_1");
        Assert.Single(session.SubscribedStreamIds);
        Assert.Equal("TR_2", session.WatchedStreamId);

        // Verify error mapping for all documented control-plane codes.
        Assert.Contains("end-to-end encrypted", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.Conflict, "e2ee_ingress_forbidden", "")), StringComparison.OrdinalIgnoreCase);
        Assert.Contains("maximum", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.Conflict, "live_stream_limit_reached", "")), StringComparison.OrdinalIgnoreCase);
        Assert.Contains("permission", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.Forbidden, "screen_share_forbidden", "")), StringComparison.OrdinalIgnoreCase);
        Assert.Contains("password", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.Forbidden, "channel_password_required", "")), StringComparison.OrdinalIgnoreCase);
        Assert.Contains("incorrect", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.Forbidden, "invalid_channel_password", "")), StringComparison.OrdinalIgnoreCase);
        Assert.Contains("unavailable", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.ServiceUnavailable, "ingress_unavailable", "")), StringComparison.OrdinalIgnoreCase);
        Assert.Contains("ingress service", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.BadGateway, "ingress_error", "")), StringComparison.OrdinalIgnoreCase);
        Assert.Contains("preset", MumboSessionStore.MapLiveApiError(new MumboApiException(HttpStatusCode.BadRequest, "invalid_live_preset", "")), StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task SessionStore_WhipE2eeGuardAndSecretWipeOnEveryLifecycleTransition()
    {
        int deleteCount = 0;
        int whipPostCount = 0;
        var transport = new MockVoiceTransport();
        var handler = CreateStandardHandler(
            channels:
            [
                new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-01-01T00:00:00Z"),
                new Channel("ch-a", "root", "Studio A", "", 1, 0, "mumbo-a", "2026-01-01T00:00:00Z", AllowScreenShare: true),
                new Channel("ch-b", "root", "Studio B", "", 2, 0, "mumbo-b", "2026-01-01T00:00:00Z", AllowScreenShare: true),
                new Channel("ch-e2ee", "root", "Secret", "", 3, 0, "mumbo-e2ee", "2026-01-01T00:00:00Z", E2eeEnabled: true, E2eeMode: "shared_key", AllowScreenShare: true),
            ],
            onWhipPost: _ =>
            {
                whipPostCount++;
                return MakeWhipResponse($"ing_{whipPostCount}", "ch-a");
            },
            onWhipDelete: (_, _) => deleteCount++);

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());

        // 1. E2EE channel refuses WHIP without hitting POST /live/whip.
        await session.JoinChannelAsync("ch-e2ee");
        Assert.Null(await session.CreateWhipIngressAsync("Title", "bypass"));
        Assert.Equal(0, whipPostCount);
        Assert.NotNull(session.WhipError);

        // 2. Title > 128 runes rejected client-side.
        await session.JoinChannelAsync("ch-a");
        Assert.Null(await session.CreateWhipIngressAsync(new string('a', 129), "bypass"));
        Assert.Equal(0, whipPostCount);

        // 3. StopWhipIngressAsync wipes secret & calls DELETE.
        EphemeralWhipSession? s1 = await session.CreateWhipIngressAsync("S1", "bypass");
        Assert.NotNull(s1);
        Assert.False(s1.IsWiped);
        Assert.DoesNotContain(SecretStreamKey, session.LatestToast?.Message ?? string.Empty);
        Assert.Equal(SecretStreamKey, s1.RevealStreamKey());
        await session.StopWhipIngressAsync();
        Assert.True(s1.IsWiped);
        Assert.Equal(string.Empty, s1.RevealStreamKey());
        Assert.Equal(string.Empty, s1.GetWhipUrl());
        Assert.Null(session.EphemeralWhipSession);
        Assert.Equal(1, deleteCount);

        // 4. ResetWhipIngressAsync wipes previous secret and creates new one.
        EphemeralWhipSession? s2 = await session.CreateWhipIngressAsync("S2", "bypass");
        Assert.NotNull(s2);
        EphemeralWhipSession? s3 = await session.ResetWhipIngressAsync("S3", "720p30");
        Assert.True(s2.IsWiped);
        Assert.NotNull(s3);
        Assert.False(s3.IsWiped);

        // 5. CloseGoLiveDialog wipes secret immediately.
        session.CloseGoLiveDialog();
        Assert.True(s3.IsWiped);
        Assert.Null(session.EphemeralWhipSession);

        // 6. Channel switch wipes secret.
        EphemeralWhipSession? s4 = await session.CreateWhipIngressAsync("S4", "bypass");
        Assert.NotNull(s4);
        await session.JoinChannelAsync("ch-b");
        Assert.True(s4.IsWiped);
        Assert.Null(session.EphemeralWhipSession);

        // 7. LeaveChannelAsync wipes secret.
        await session.JoinChannelAsync("ch-a");
        EphemeralWhipSession? s5 = await session.CreateWhipIngressAsync("S5", "bypass");
        Assert.NotNull(s5);
        await session.LeaveChannelAsync();
        Assert.True(s5.IsWiped);
        Assert.Null(session.EphemeralWhipSession);

        // 8. DisconnectAsync wipes secret.
        await session.JoinChannelAsync("ch-a");
        EphemeralWhipSession? s6 = await session.CreateWhipIngressAsync("S6", "bypass");
        Assert.NotNull(s6);
        await session.DisconnectAsync();
        Assert.True(s6.IsWiped);
        Assert.Null(session.EphemeralWhipSession);

        // 9. Server switch (ConnectAsync) wipes secret.
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");
        EphemeralWhipSession? s7 = await session.CreateWhipIngressAsync("S7", "bypass");
        Assert.NotNull(s7);
        await session.ConnectAsync(DefaultBookmark());
        Assert.True(s7.IsWiped);
        Assert.Null(session.EphemeralWhipSession);

        // 10. Dispose wipes secret.
        await session.JoinChannelAsync("ch-a");
        EphemeralWhipSession? s8 = await session.CreateWhipIngressAsync("S8", "bypass");
        Assert.NotNull(s8);
        session.Dispose();
        Assert.True(s8.IsWiped);
    }

    [Fact]
    public async Task SessionStore_WhipSecretWipedOnUnexpectedDisconnectAndSameServerReconnect()
    {
        var transport = new DisconnectingVoiceTransport();
        var handler = CreateStandardHandler(
            channels:
            [
                new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-01-01T00:00:00Z"),
                new Channel("ch-a", "root", "Studio A", "", 1, 0, "mumbo-a", "2026-01-01T00:00:00Z", AllowScreenShare: true),
            ],
            onWhipPost: _ => MakeWhipResponse("ing_reconn", "ch-a"));

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");

        EphemeralWhipSession? s1 = await session.CreateWhipIngressAsync("R1", "bypass");
        Assert.NotNull(s1);
        transport.SimulateState(VoiceConnectionState.Reconnecting);
        Assert.True(s1.IsWiped);
        Assert.Null(session.EphemeralWhipSession);

        transport.SimulateState(VoiceConnectionState.Connected);
        EphemeralWhipSession? s2 = await session.CreateWhipIngressAsync("R2", "bypass");
        Assert.NotNull(s2);
        transport.SimulateState(VoiceConnectionState.Disconnected);
        Assert.True(s2.IsWiped);
        Assert.Null(session.EphemeralWhipSession);
    }

    [Fact]
    public async Task SessionStore_SseLiveStreamEnded_UnsubscribesWatchedStream()
    {
        var streamPayload = """
        event: live_stream_started
        id: 1
        data: {"id":1,"type":"live_stream_started","channel_id":"ch-a","live_stream":{"stream_id":"st-1","channel_id":"ch-a","room_name":"mumbo-a","source":"screen_share","participant_identity":"bob","status":"live","has_audio":false,"has_video":true,"track_sid":"TR_1","title":"Bob Screen"}}

        event: live_stream_ended
        id: 2
        data: {"id":2,"type":"live_stream_ended","channel_id":"ch-a","live_stream":{"stream_id":"st-1","channel_id":"ch-a","room_name":"mumbo-a","source":"screen_share","participant_identity":"bob","status":"ending","has_audio":false,"has_video":true,"track_sid":"TR_1","title":"Bob Screen"}}

        """;

        var startedGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var endGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var transport = new MockVoiceTransport();
        var handler = new DelegateHttpMessageHandler(async (req, ct) =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return JsonOk(new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonOk(new ServerInfo("Test", "1.0", "1", LiveKitUrl, "root", 2));
            if (path == "/api/v1/channels") return JsonOk(new ChannelsResponse(
                [new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-01-01T00:00:00Z"),
                 new Channel("ch-a", "root", "Studio A", "", 1, 0, "mumbo-a", "2026-01-01T00:00:00Z", AllowScreenShare: true)]));
            if (path == "/api/v1/presence") return JsonOk(new PresenceResponse([]));
            if (path == "/api/v1/channels/ch-a/token") return JsonOk(new JoinTokenResponse(LiveKitUrl, JoinJwt, "ch-a", "mumbo-a", "alice", "Alice", "2099-01-01T00:00:00Z", AllowScreenShare: true));
            if (path == "/api/v1/channels/ch-a/live") return JsonOk(new ChannelLiveResponse("ch-a", "mumbo-a", false, true, 2, 0, []));
            if (path == "/api/v1/events")
            {
                string[] parts = streamPayload.Split("event: live_stream_ended", 2);
                var ms = new MemoryStream(Encoding.UTF8.GetBytes(parts[0]));
                startedGate.TrySetResult(true);
                await endGate.Task.WaitAsync(ct);
                ms.Position = ms.Length;
                byte[] tail = Encoding.UTF8.GetBytes("event: live_stream_ended" + parts[1]);
                ms.Write(tail, 0, tail.Length);
                ms.Position = 0;
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StreamContent(ms)
                    {
                        Headers = { ContentType = new MediaTypeHeaderValue("text/event-stream") },
                    },
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var session = CreateSession(handler, transport);
        session.AutoWatchLive = true;
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");
        await startedGate.Task;
        endGate.SetResult(true);

        // Wait briefly for SSE consumer to process both events.
        for (int i = 0; i < 40 && session.GetLiveStreamCountForChannel("ch-a") > 0; i++)
        {
            await Task.Delay(25);
        }

        Assert.Equal(0, session.GetLiveStreamCountForChannel("ch-a"));
        Assert.Empty(session.SubscribedStreamIds);
    }

    [Fact]
    public async Task SessionStore_SseLiveStreamEnded_UnsubscribesEvenWithAsyncSynchronizationContext()
    {
        var queuedCtx = new DeferredSynchronizationContext();
        var transport = new MockVoiceTransport();
        var handler = CreateStandardHandler(
            channels:
            [
                new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-01-01T00:00:00Z"),
                new Channel("ch-a", "root", "Studio A", "", 1, 0, "mumbo-a", "2026-01-01T00:00:00Z", AllowScreenShare: true),
            ]);

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");

        LiveStream liveStream = MakeStream("st-async-1", "ch-a", "TR_ASYNC_1", "screen_share");
        await session.HandleServerEventAsync(
            new ServerEvent(Id: 1, Type: "live_stream_started", ChannelId: "ch-a", LiveStream: liveStream),
            queuedCtx,
            CancellationToken.None);
        // Flush only the start event onto UI context so the stream is in _liveStreamsByChannel.
        while (queuedCtx.Posted.TryDequeue(out Action? work))
        {
            work();
        }

        Assert.True(await session.WatchStreamAsync("TR_ASYNC_1"));
        Assert.Single(session.SubscribedStreamIds);

        // Process live_stream_ended WITHOUT flushing queuedCtx.
        // Prior bug posted RemoveLiveStream asynchronously so removedKey stayed null.
        await session.HandleServerEventAsync(
            new ServerEvent(Id: 2, Type: "live_stream_ended", ChannelId: "ch-a", LiveStream: liveStream with { Status = "ending" }),
            queuedCtx,
            CancellationToken.None);

        Assert.Empty(session.SubscribedStreamIds);
        Assert.Equal(0, session.GetLiveStreamCountForChannel("ch-a"));
        Assert.Equal(0, transport.GetLiveTracksSnapshot()!.SubscribedVideoCount);
    }

    private sealed class DeferredSynchronizationContext : SynchronizationContext
    {
        public readonly System.Collections.Concurrent.ConcurrentQueue<Action> Posted = new();

        public override void Post(SendOrPostCallback d, object? state) =>
            Posted.Enqueue(() => d(state));
    }

    private static MumboSessionStore CreateSession(HttpMessageHandler handler, IVoiceTransport transport) =>
        new(
            transport: transport,
            clientFactory: url => new MumboApiClient(url, new HttpClient(handler, disposeHandler: false)),
            presencePollInterval: TimeSpan.FromMinutes(10));

    private static ServerBookmark DefaultBookmark() =>
        new("test", "Test Server", BaseUrl, "alice", "Alice");

    private static LiveStream MakeStream(string id, string channelId, string trackSid, string source) =>
        new(
            StreamId: id,
            ChannelId: channelId,
            RoomName: $"mumbo-{channelId}",
            Source: source,
            ParticipantIdentity: "bob",
            Status: "live",
            HasAudio: true,
            HasVideo: true,
            TrackSid: trackSid,
            Title: $"Stream {id}",
            Preset: "720p30");

    private static CreateWhipIngressResponse MakeWhipResponse(string ingressId, string channelId) =>
        new(
            IngressId: ingressId,
            ChannelId: channelId,
            RoomName: $"mumbo-{channelId}",
            ParticipantIdentity: $"whip-{ingressId}",
            OwnerIdentity: "alice",
            Title: "Test WHIP",
            Preset: "bypass",
            EnableTranscoding: false,
            WhipUrl: SecretWhipUrl,
            StreamKey: SecretStreamKey,
            HasStreamKey: true,
            Status: "pending",
            CreatedAt: "2026-12-25T16:00:00Z",
            IdleExpiresAt: "2026-12-25T16:15:00Z");

    private static DelegateHttpMessageHandler CreateStandardHandler(
        IReadOnlyList<Channel> channels,
        IReadOnlyDictionary<string, IReadOnlyList<LiveStream>>? liveStreams = null,
        Func<string, CreateWhipIngressResponse>? onWhipPost = null,
        Action<string, string>? onWhipDelete = null) =>
        new((req, _) =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return Task.FromResult(JsonOk(new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonOk(new ServerInfo("Test", "1.0", "1", LiveKitUrl, "root", channels.Count)));
            if (path == "/api/v1/channels") return Task.FromResult(JsonOk(new ChannelsResponse(channels)));
            if (path == "/api/v1/presence") return Task.FromResult(JsonOk(new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));

            if (path.EndsWith("/token", StringComparison.Ordinal))
            {
                string chId = path.Split('/')[4];
                Channel? ch = channels.FirstOrDefault(c => c.Id == chId);
                return Task.FromResult(JsonOk(new JoinTokenResponse(
                    LiveKitUrl,
                    JoinJwt,
                    chId,
                    ch?.RoomName ?? $"mumbo-{chId}",
                    "alice",
                    "Alice",
                    "2099-01-01T00:00:00Z",
                    E2eeEnabled: ch?.E2eeEnabled ?? false,
                    E2eeMode: ch?.E2eeMode ?? "none",
                    AllowScreenShare: ch?.AllowScreenShare ?? false)));
            }

            if (req.Method == HttpMethod.Get && path.EndsWith("/live", StringComparison.Ordinal))
            {
                string chId = path.Split('/')[4];
                Channel? ch = channels.FirstOrDefault(c => c.Id == chId);
                IReadOnlyList<LiveStream> list = liveStreams is not null && liveStreams.TryGetValue(chId, out IReadOnlyList<LiveStream>? found)
                    ? found
                    : [];
                return Task.FromResult(JsonOk(new ChannelLiveResponse(
                    ChannelId: chId,
                    RoomName: ch?.RoomName ?? $"mumbo-{chId}",
                    E2eeEnabled: ch?.E2eeEnabled ?? false,
                    WhipAvailable: !(ch?.E2eeEnabled ?? false),
                    MaxConcurrentStreams: 2,
                    ActiveCount: list.Count,
                    Streams: list)));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/live/whip", StringComparison.Ordinal))
            {
                string chId = path.Split('/')[4];
                CreateWhipIngressResponse resp = onWhipPost?.Invoke(chId) ?? MakeWhipResponse("ing_default", chId);
                return Task.FromResult(JsonStatus(HttpStatusCode.Created, resp));
            }

            if (req.Method == HttpMethod.Delete && path.Contains("/live/whip/", StringComparison.Ordinal))
            {
                string[] segs = path.Split('/');
                string chId = segs[4];
                string ingId = segs[7];
                onWhipDelete?.Invoke(chId, ingId);
                return Task.FromResult(JsonOk(new DeleteWhipIngressResponse(ingId, chId, $"mumbo-{chId}", true)));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

    private static HttpResponseMessage JsonOk<T>(T payload) => JsonStatus(HttpStatusCode.OK, payload);

    private static HttpResponseMessage JsonStatus<T>(HttpStatusCode code, T payload) =>
        new(code)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json"),
        };

    private sealed class DisconnectingVoiceTransport : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;
        public string? ActiveChannelId { get; private set; }
        public string? ActiveRoomName { get; private set; }
        public bool IsMuted { get; private set; }
        public bool IsDeafened { get; private set; }
        public bool IsTransmitting { get; private set; }
        public IReadOnlyList<ParticipantState> Participants => [];
        public event EventHandler? StateChanged;

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            ConnectionState = VoiceConnectionState.Connected;
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            ConnectionState = VoiceConnectionState.Disconnected;
            ActiveChannelId = null;
            ActiveRoomName = null;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) { IsMuted = muted; return Task.CompletedTask; }
        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) { IsDeafened = deafened; return Task.CompletedTask; }
        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) { IsTransmitting = transmitting; return Task.CompletedTask; }

        public void SimulateState(VoiceConnectionState next)
        {
            ConnectionState = next;
            if (next == VoiceConnectionState.Disconnected)
            {
                ActiveChannelId = null;
                ActiveRoomName = null;
            }

            StateChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    private sealed class DelegateHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> sendAsync) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            sendAsync(request, cancellationToken);
    }
}
