using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// <see cref="IVoiceTransport"/> adapter backed by the native <c>mumbo_voice</c> C ABI.
/// Falls back gracefully to <see cref="MockVoiceTransport"/> when <c>mumbo_voice.dll</c>
/// cannot be loaded at runtime.
/// </summary>
public sealed class NativeVoiceTransport : IVoiceTransport, IDisposable
{
    public const string NativeBackendName = "mumbo-voice-native";
    public const string FallbackBackendName = "mock-fallback";

    /// <summary>
    /// Target 25 FPS (40ms) polling cadence for responsive PCM audio metering and speaking indicators.
    /// </summary>
    internal static readonly TimeSpan DefaultPollInterval = TimeSpan.FromMilliseconds(40);

    private const float AudioLevelEpsilon = 0.005f;

    private static readonly AsyncLocal<bool> InPollCallback = new();

    private readonly object _sync = new();
    private readonly IVoiceTransport? _fallback;
    private readonly Func<nint, string, int> _connectNative;
    private readonly Func<nint, int> _disconnectNative;
    private readonly Action<nint> _destroyNative;
    private readonly Func<nint, string?> _listAudioDevicesNative;
    private readonly Func<nint, string?, int> _setInputDeviceNative;
    private readonly Func<nint, string?, int> _setOutputDeviceNative;
    private readonly Func<nint, uint, bool, bool, int> _setAudioQualityNative;
    private readonly Func<nint, string, int> _setAudioRoleNative;
    private readonly Func<nint, string?> _audioRoleStatusJsonNative;
    private readonly Func<nint, int> _startLocalMicPreviewNative;
    private readonly Func<nint, int> _stopLocalMicPreviewNative;
    private readonly Func<nint, bool> _isLocalMicPreviewActiveNative;
    private readonly Func<nint, float> _localMicPreviewLevelNative;
    private readonly Func<nint, string, string, string?, ulong> _switchBeginNative;
    private readonly Func<nint, ulong, string, int> _switchConnectNative;
    private readonly Func<nint, ulong, int> _switchCancelNative;
    private readonly Func<nint, string?> _switchStatusJsonNative;
    private readonly Func<nint, string?> _liveTracksJsonNative;
    private readonly Func<nint, string, bool, int> _setVideoTrackSubscribedNative;
    private readonly PollVideoFrameRgbaDelegate _pollVideoFrameRgbaNative;
    private readonly Func<nint, string?, float, int> _setScreenAudioVolumeNative;
    private readonly Func<nint, bool, string?, int> _setScreenShareEnabledNative;
    private readonly Func<nint, string, int> _connectStreamRoomNative;
    private readonly Func<nint, int> _disconnectStreamRoomNative;
    private readonly Func<nint, string?> _streamRoomStatusJsonNative;
    private readonly Func<nint, string, int> _audioMixConfigureNative;
    private readonly Func<nint, string, int> _audioMixEventNative;
    private readonly Func<nint, string?> _audioMixPollActionsNative;
    private readonly Func<nint, string?> _audioMixStatusJsonNative;
    private readonly Func<string?>? _stateJsonProvider;

    internal delegate int PollVideoFrameRgbaDelegate(
        nint handle,
        string trackSid,
        Span<byte> destination,
        out uint width,
        out uint height,
        out uint stride,
        out long timestampUs);
    private readonly Func<JoinTokenResponse, int>? _connectHandler;
    private readonly Func<int>? _disconnectHandler;
    private readonly Func<bool, int>? _setMutedHandler;
    private readonly Func<bool, int>? _setDeafenedHandler;
    private readonly Func<bool, int>? _setTransmittingHandler;
    private readonly TimeSpan _pollInterval;

    private IReadOnlyList<ParticipantState> _nativeParticipants = [];
    private string? _lastSnapshotJson;
    private float _localAudioLevel;
    private float _localInputMonitorLevel;
    private float _localInputMonitorDbfs = MumboVoiceNative.MinMonitorDbfs;
    private CancellationTokenSource? _pollCts;
    private Task? _pollTask;
    private nint _handle;
    private bool _disposed;
    private bool _warmSwitchSupported;
    private bool _liveStageSupported;
    private bool _streamRoomSupported = true;
    private bool _audioRoleSupported = true;
    private bool _audioMixSupported = true;
    private AudioMixNativeStatus _audioMixStatus = AudioMixNativeStatus.Default;
    private string _configuredMixerIdentity = AudioMixConstants.DefaultMixerIdentity;
    private string _configuredMixTrackName = string.Empty;
    private bool _mixTrackSubscribed;
    private bool _isMixTrackPlayoutMuted;
    private readonly HashSet<string> _subscribedDirectIdentities = new(StringComparer.Ordinal);
    private readonly Dictionary<string, float> _localParticipantGains = new(StringComparer.Ordinal);
    private Dictionary<string, SpeakerMixPreference>? _initialAudioMixSpeakers;
    private ulong _activeSwitchGeneration;
    private ulong _localNextSwitchGeneration;
    private string? _activeServerUrl;
    private string? _activeStreamServerUrl;
    private StreamRoomStatusSnapshot _streamRoomStatus = StreamRoomStatusSnapshot.Disconnected;
    private ChannelSwitchStatus _switchStatus = ChannelSwitchStatus.Idle;
    private double _lastMediaConnectMs = double.NaN;
    private Action<string, double>? _mediaConnectTimingHook;
    private VoiceConnectionState _connectionState = VoiceConnectionState.Disconnected;
    private string? _activeChannelId;
    private string? _activeRoomName;
    private string? _localIdentity;
    private string? _selectedInputDeviceId;
    private string? _selectedOutputDeviceId;
    private AudioQualityProfile _audioQualityProfile = AudioQualityProfile.Voice;
    private bool _hasLocalAudioQualityOverride;
    private bool _hasRoomAudioPolicy;
    private uint _audioBitrateBps = AudioQualityDefaults.DefaultBitrateBps;
    private bool _hiResAudioEnabled;
    private bool _autoGainControlEnabled = true;
    private AudioRole _audioRole = AudioRole.NonDuckingMedia;
    private bool _hasLocalAudioRoleOverride;
    private ActiveAecMode _activeAecMode = ActiveAecMode.None;
    private AudioRoleStatus _audioRoleStatus = AudioRoleStatus.CreateDefault(AudioRole.NonDuckingMedia);
    private bool _isMuted;
    private bool _isDeafened;
    private bool _isTransmitting;
    private bool _isPttActive;
    private TransmitMode _transmitMode = TransmitMode.VoiceActivity;
    private bool _isPostVadGateOpen;
    private bool _localMicPreviewActive;
    private float _localMicPreviewLevel;
    private LoopbackMode _loopbackMode = LoopbackMode.Off;
    private double _loopbackGain = LoopbackDefaults.DefaultGain;
    private bool _loopbackUplinkPaused;
    private float _loopbackAudioLevel;
    private LoopbackTelemetry? _loopbackTelemetry;
    private E2eeStatusSnapshot _e2eeStatus = E2eeStatusSnapshot.Disabled;

    private NativeVoiceTransport(nint handle)
    {
        _handle = handle;
        _connectNative = MumboVoiceNative.Connect;
        _disconnectNative = MumboVoiceNative.Disconnect;
        _destroyNative = MumboVoiceNative.DestroyHandle;
        _listAudioDevicesNative = MumboVoiceNative.ListAudioDevicesJson;
        _setInputDeviceNative = MumboVoiceNative.SetInputDevice;
        _setOutputDeviceNative = MumboVoiceNative.SetOutputDevice;
        _setAudioQualityNative = MumboVoiceNative.SetAudioQuality;
        _setAudioRoleNative = MumboVoiceNative.SetAudioRole;
        _audioRoleStatusJsonNative = MumboVoiceNative.GetAudioRoleStatusJson;
        _startLocalMicPreviewNative = MumboVoiceNative.StartLocalMicPreview;
        _stopLocalMicPreviewNative = MumboVoiceNative.StopLocalMicPreview;
        _isLocalMicPreviewActiveNative = MumboVoiceNative.IsLocalMicPreviewActive;
        _localMicPreviewLevelNative = MumboVoiceNative.GetLocalMicPreviewLevel;
        _switchBeginNative = MumboVoiceNative.SwitchBegin;
        _switchConnectNative = MumboVoiceNative.SwitchConnect;
        _switchCancelNative = MumboVoiceNative.SwitchCancel;
        _switchStatusJsonNative = MumboVoiceNative.GetSwitchStatusJson;
        _liveTracksJsonNative = MumboVoiceNative.GetLiveTracksJson;
        _setVideoTrackSubscribedNative = MumboVoiceNative.SetVideoTrackSubscribed;
        _pollVideoFrameRgbaNative = MumboVoiceNative.PollVideoFrameRgba;
        _setScreenAudioVolumeNative = MumboVoiceNative.SetScreenAudioVolume;
        _setScreenShareEnabledNative = MumboVoiceNative.SetScreenShareEnabled;
        _connectStreamRoomNative = MumboVoiceNative.ConnectStreamRoom;
        _disconnectStreamRoomNative = MumboVoiceNative.DisconnectStreamRoom;
        _streamRoomStatusJsonNative = MumboVoiceNative.GetStreamRoomStatusJson;
        _audioMixConfigureNative = MumboVoiceNative.AudioMixConfigureJson;
        _audioMixEventNative = MumboVoiceNative.AudioMixEventJson;
        _audioMixPollActionsNative = MumboVoiceNative.PollAudioMixActionsJson;
        _audioMixStatusJsonNative = MumboVoiceNative.GetAudioMixStatusJson;
        _warmSwitchSupported = true;
        _liveStageSupported = true;
        _streamRoomSupported = true;
        _audioMixSupported = true;
        _pollInterval = DefaultPollInterval;
    }

    internal NativeVoiceTransport(
        nint handle,
        Func<nint, string, int> connectNative,
        Func<nint, int> disconnectNative,
        Action<nint> destroyNative,
        Func<string?>? stateJsonProvider = null,
        Func<nint, string?>? listAudioDevicesNative = null,
        Func<nint, string?, int>? setInputDeviceNative = null,
        Func<nint, string?, int>? setOutputDeviceNative = null,
        Func<nint, int>? startLocalMicPreviewNative = null,
        Func<nint, int>? stopLocalMicPreviewNative = null,
        Func<nint, bool>? isLocalMicPreviewActiveNative = null,
        Func<nint, float>? localMicPreviewLevelNative = null,
        Func<nint, uint, bool, bool, int>? setAudioQualityNative = null,
        Func<nint, string, string, string?, ulong>? switchBeginNative = null,
        Func<nint, ulong, string, int>? switchConnectNative = null,
        Func<nint, ulong, int>? switchCancelNative = null,
        Func<nint, string?>? switchStatusJsonNative = null,
        Func<nint, string?>? liveTracksJsonNative = null,
        Func<nint, string, bool, int>? setVideoTrackSubscribedNative = null,
        PollVideoFrameRgbaDelegate? pollVideoFrameRgbaNative = null,
        Func<nint, string?, float, int>? setScreenAudioVolumeNative = null,
        Func<nint, bool, string?, int>? setScreenShareEnabledNative = null,
        Func<nint, string, int>? setAudioRoleNative = null,
        Func<nint, string?>? audioRoleStatusJsonNative = null,
        Func<nint, string, int>? connectStreamRoomNative = null,
        Func<nint, int>? disconnectStreamRoomNative = null,
        Func<nint, string?>? streamRoomStatusJsonNative = null,
        Func<nint, string, int>? audioMixConfigureNative = null,
        Func<nint, string, int>? audioMixEventNative = null,
        Func<nint, string?>? audioMixPollActionsNative = null,
        Func<nint, string?>? audioMixStatusJsonNative = null)
    {
        _handle = handle;
        _connectNative = connectNative ?? throw new ArgumentNullException(nameof(connectNative));
        _disconnectNative = disconnectNative ?? throw new ArgumentNullException(nameof(disconnectNative));
        _destroyNative = destroyNative ?? throw new ArgumentNullException(nameof(destroyNative));
        _listAudioDevicesNative = listAudioDevicesNative ?? (_ => null);
        _setInputDeviceNative = setInputDeviceNative ?? ((_, _) => 0);
        _setOutputDeviceNative = setOutputDeviceNative ?? ((_, _) => 0);
        _setAudioQualityNative = setAudioQualityNative ?? ((_, _, _, _) => 0);
        _setAudioRoleNative = setAudioRoleNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _audioRoleStatusJsonNative = audioRoleStatusJsonNative ?? (_ => null);
        _audioRoleSupported = true;
        _startLocalMicPreviewNative = startLocalMicPreviewNative ?? (_ => 0);
        _stopLocalMicPreviewNative = stopLocalMicPreviewNative ?? (_ => 0);
        _isLocalMicPreviewActiveNative = isLocalMicPreviewActiveNative ?? (_ => false);
        _localMicPreviewLevelNative = localMicPreviewLevelNative ?? (_ => 0f);
        _warmSwitchSupported = switchBeginNative is not null && switchConnectNative is not null;
        _switchBeginNative = switchBeginNative ?? ((_, _, _, _) => 0UL);
        _switchConnectNative = switchConnectNative ?? ((_, _, _) => -1);
        _switchCancelNative = switchCancelNative ?? ((_, _) => 0);
        _switchStatusJsonNative = switchStatusJsonNative ?? (_ => null);
        _liveStageSupported = liveTracksJsonNative is not null
            || setVideoTrackSubscribedNative is not null
            || pollVideoFrameRgbaNative is not null
            || setScreenAudioVolumeNative is not null
            || setScreenShareEnabledNative is not null;
        _liveTracksJsonNative = liveTracksJsonNative ?? (_ => null);
        _setVideoTrackSubscribedNative = setVideoTrackSubscribedNative ?? ((_, _, _) => MumboVoiceNative.StatusOk);
        _pollVideoFrameRgbaNative = pollVideoFrameRgbaNative ?? ((nint _, string _, Span<byte> _, out uint w, out uint h, out uint s, out long ts) =>
        {
            w = 0; h = 0; s = 0; ts = 0;
            return MumboVoiceNative.StatusNoFrame;
        });
        _setScreenAudioVolumeNative = setScreenAudioVolumeNative ?? ((_, _, _) => MumboVoiceNative.StatusOk);
        _setScreenShareEnabledNative = setScreenShareEnabledNative ?? ((_, _, _) => MumboVoiceNative.StatusOk);
        _streamRoomSupported = connectStreamRoomNative is not null
            || disconnectStreamRoomNative is not null
            || streamRoomStatusJsonNative is not null;
        _connectStreamRoomNative = connectStreamRoomNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _disconnectStreamRoomNative = disconnectStreamRoomNative ?? (_ => MumboVoiceNative.StatusOk);
        _streamRoomStatusJsonNative = streamRoomStatusJsonNative ?? (_ => null);
        _audioMixSupported = audioMixConfigureNative is not null
            || audioMixEventNative is not null
            || audioMixPollActionsNative is not null
            || audioMixStatusJsonNative is not null;
        _audioMixConfigureNative = audioMixConfigureNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _audioMixEventNative = audioMixEventNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _audioMixPollActionsNative = audioMixPollActionsNative ?? (_ => null);
        _audioMixStatusJsonNative = audioMixStatusJsonNative ?? (_ => null);
        _stateJsonProvider = stateJsonProvider ?? (() => null);
        _pollInterval = DefaultPollInterval;
    }

    internal NativeVoiceTransport(IVoiceTransport fallback)
    {
        _fallback = fallback ?? throw new ArgumentNullException(nameof(fallback));
        _connectNative = MumboVoiceNative.Connect;
        _disconnectNative = MumboVoiceNative.Disconnect;
        _destroyNative = MumboVoiceNative.DestroyHandle;
        _listAudioDevicesNative = _ => null;
        _setInputDeviceNative = (_, _) => 0;
        _setOutputDeviceNative = (_, _) => 0;
        _setAudioQualityNative = (_, _, _, _) => 0;
        _setAudioRoleNative = (_, _) => MumboVoiceNative.StatusOk;
        _audioRoleStatusJsonNative = _ => null;
        _startLocalMicPreviewNative = _ => 0;
        _stopLocalMicPreviewNative = _ => 0;
        _isLocalMicPreviewActiveNative = _ => false;
        _localMicPreviewLevelNative = _ => 0f;
        _switchBeginNative = (_, _, _, _) => 0UL;
        _switchConnectNative = (_, _, _) => -1;
        _switchCancelNative = (_, _) => 0;
        _switchStatusJsonNative = _ => null;
        _liveTracksJsonNative = _ => null;
        _setVideoTrackSubscribedNative = (_, _, _) => MumboVoiceNative.StatusOk;
        _pollVideoFrameRgbaNative = (nint _, string _, Span<byte> _, out uint w, out uint h, out uint s, out long ts) =>
        {
            w = 0; h = 0; s = 0; ts = 0;
            return MumboVoiceNative.StatusNoFrame;
        };
        _setScreenAudioVolumeNative = (_, _, _) => MumboVoiceNative.StatusOk;
        _setScreenShareEnabledNative = (_, _, _) => MumboVoiceNative.StatusOk;
        _connectStreamRoomNative = (_, _) => MumboVoiceNative.StatusOk;
        _disconnectStreamRoomNative = _ => MumboVoiceNative.StatusOk;
        _streamRoomStatusJsonNative = _ => null;
        _audioMixConfigureNative = (_, _) => MumboVoiceNative.StatusOk;
        _audioMixEventNative = (_, _) => MumboVoiceNative.StatusOk;
        _audioMixPollActionsNative = _ => null;
        _audioMixStatusJsonNative = _ => null;
        _streamRoomSupported = false;
        _audioMixSupported = false;
        _pollInterval = DefaultPollInterval;
        _fallback.StateChanged += OnFallbackStateChanged;
        _fallback.SwitchStatusChanged += OnFallbackSwitchStatusChanged;
        _fallback.AudioMixActionsAvailable += OnFallbackAudioMixActionsAvailable;
    }

    internal NativeVoiceTransport(
        Func<string?> stateJsonProvider,
        TimeSpan? pollInterval = null,
        Func<JoinTokenResponse, int>? connectHandler = null,
        Func<int>? disconnectHandler = null,
        Func<bool, int>? setMutedHandler = null,
        Func<bool, int>? setDeafenedHandler = null,
        Func<bool, int>? setTransmittingHandler = null,
        Func<nint, string?>? listAudioDevicesNative = null,
        Func<nint, string?, int>? setInputDeviceNative = null,
        Func<nint, string?, int>? setOutputDeviceNative = null,
        Func<nint, int>? startLocalMicPreviewNative = null,
        Func<nint, int>? stopLocalMicPreviewNative = null,
        Func<nint, bool>? isLocalMicPreviewActiveNative = null,
        Func<nint, float>? localMicPreviewLevelNative = null,
        Func<nint, uint, bool, bool, int>? setAudioQualityNative = null,
        Func<nint, string, int>? setAudioRoleNative = null,
        Func<nint, string?>? audioRoleStatusJsonNative = null,
        Func<nint, string, int>? connectStreamRoomNative = null,
        Func<nint, int>? disconnectStreamRoomNative = null,
        Func<nint, string?>? streamRoomStatusJsonNative = null,
        Func<nint, string, int>? audioMixConfigureNative = null,
        Func<nint, string, int>? audioMixEventNative = null,
        Func<nint, string?>? audioMixPollActionsNative = null,
        Func<nint, string?>? audioMixStatusJsonNative = null)
    {
        _connectNative = MumboVoiceNative.Connect;
        _disconnectNative = MumboVoiceNative.Disconnect;
        _destroyNative = MumboVoiceNative.DestroyHandle;
        _listAudioDevicesNative = listAudioDevicesNative ?? (_ => null);
        _setInputDeviceNative = setInputDeviceNative ?? ((_, _) => 0);
        _setOutputDeviceNative = setOutputDeviceNative ?? ((_, _) => 0);
        _setAudioQualityNative = setAudioQualityNative ?? ((_, _, _, _) => 0);
        _setAudioRoleNative = setAudioRoleNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _audioRoleStatusJsonNative = audioRoleStatusJsonNative ?? (_ => null);
        _audioRoleSupported = true;
        _startLocalMicPreviewNative = startLocalMicPreviewNative ?? (_ => 0);
        _stopLocalMicPreviewNative = stopLocalMicPreviewNative ?? (_ => 0);
        _isLocalMicPreviewActiveNative = isLocalMicPreviewActiveNative ?? (_ => false);
        _localMicPreviewLevelNative = localMicPreviewLevelNative ?? (_ => 0f);
        _switchBeginNative = (_, _, _, _) => 0UL;
        _switchConnectNative = (_, _, _) => -1;
        _switchCancelNative = (_, _) => 0;
        _switchStatusJsonNative = _ => null;
        _liveTracksJsonNative = _ => null;
        _setVideoTrackSubscribedNative = (_, _, _) => MumboVoiceNative.StatusOk;
        _pollVideoFrameRgbaNative = (nint _, string _, Span<byte> _, out uint w, out uint h, out uint s, out long ts) =>
        {
            w = 0; h = 0; s = 0; ts = 0;
            return MumboVoiceNative.StatusNoFrame;
        };
        _setScreenAudioVolumeNative = (_, _, _) => MumboVoiceNative.StatusOk;
        _setScreenShareEnabledNative = (_, _, _) => MumboVoiceNative.StatusOk;
        _streamRoomSupported = connectStreamRoomNative is not null
            || disconnectStreamRoomNative is not null
            || streamRoomStatusJsonNative is not null;
        _connectStreamRoomNative = connectStreamRoomNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _disconnectStreamRoomNative = disconnectStreamRoomNative ?? (_ => MumboVoiceNative.StatusOk);
        _streamRoomStatusJsonNative = streamRoomStatusJsonNative ?? (_ => null);
        _audioMixSupported = audioMixConfigureNative is not null
            || audioMixEventNative is not null
            || audioMixPollActionsNative is not null
            || audioMixStatusJsonNative is not null;
        _audioMixConfigureNative = audioMixConfigureNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _audioMixEventNative = audioMixEventNative ?? ((_, _) => MumboVoiceNative.StatusOk);
        _audioMixPollActionsNative = audioMixPollActionsNative ?? (_ => null);
        _audioMixStatusJsonNative = audioMixStatusJsonNative ?? (_ => null);
        _stateJsonProvider = stateJsonProvider ?? throw new ArgumentNullException(nameof(stateJsonProvider));
        TimeSpan resolvedInterval = pollInterval ?? DefaultPollInterval;
        if (resolvedInterval <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(pollInterval), "Poll interval must be positive.");
        }

        _pollInterval = resolvedInterval;
        _connectHandler = connectHandler ?? (_ => 0);
        _disconnectHandler = disconnectHandler ?? (() => 0);
        _setMutedHandler = setMutedHandler ?? (_ => 0);
        _setDeafenedHandler = setDeafenedHandler ?? (_ => 0);
        _setTransmittingHandler = setTransmittingHandler ?? (_ => 0);
    }

    ~NativeVoiceTransport()
    {
        Dispose(disposing: false);
    }

    /// <summary>
    /// Name of the active backend: <see cref="NativeBackendName"/> when backed by
    /// <c>mumbo_voice</c>, or <see cref="FallbackBackendName"/> when using the mock fallback.
    /// </summary>
    public string BackendName => _fallback is null ? NativeBackendName : FallbackBackendName;

    /// <summary>Whether the transport is actively backed by the native <c>mumbo_voice</c> handle.</summary>
    public bool IsUsingNativeBackend => _fallback is null;

    public VoiceConnectionState ConnectionState
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ConnectionState;
            }

            lock (_sync)
            {
                return _connectionState;
            }
        }
    }

    public string? ActiveChannelId
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ActiveChannelId;
            }

            lock (_sync)
            {
                return _activeChannelId;
            }
        }
    }

    public string? ActiveRoomName
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ActiveRoomName;
            }

            lock (_sync)
            {
                return _activeRoomName;
            }
        }
    }

    public string? ActiveVoiceServerUrl
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ActiveVoiceServerUrl;
            }

            lock (_sync)
            {
                return _activeServerUrl;
            }
        }
    }

    public string? ActiveStreamServerUrl
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ActiveStreamServerUrl;
            }

            lock (_sync)
            {
                return _activeStreamServerUrl;
            }
        }
    }

    public StreamRoomStatusSnapshot StreamRoomStatus
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.StreamRoomStatus;
            }

            lock (_sync)
            {
                return _streamRoomStatus;
            }
        }
    }

    public bool IsMuted
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsMuted;
            }

            lock (_sync)
            {
                return _isMuted;
            }
        }
    }

    public bool IsDeafened
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsDeafened;
            }

            lock (_sync)
            {
                return _isDeafened;
            }
        }
    }

    public bool IsTransmitting
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsTransmitting;
            }

            lock (_sync)
            {
                return _isTransmitting;
            }
        }
    }

    public bool IsPttActive
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback is MockVoiceTransport mock && mock.IsPttActive;
            }

            lock (_sync)
            {
                return _isPttActive;
            }
        }
    }

    public bool IsLocalMicPreviewActive
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsLocalMicPreviewActive;
            }

            lock (_sync)
            {
                if (_disposed)
                {
                    return false;
                }

                return _localMicPreviewActive || (_handle != nint.Zero && _isLocalMicPreviewActiveNative(_handle));
            }
        }
    }

    public float LocalMicPreviewLevel
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LocalMicPreviewLevel;
            }

            lock (_sync)
            {
                if (_disposed || !_localMicPreviewActive)
                {
                    return 0f;
                }

                if (_handle != nint.Zero)
                {
                    return SanitizeAudioLevel(_localMicPreviewLevelNative(_handle));
                }

                return _localMicPreviewLevel;
            }
        }
    }

    public LoopbackMode LoopbackMode
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LoopbackMode;
            }

            lock (_sync)
            {
                return _loopbackMode;
            }
        }
    }

    public double LoopbackGain
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LoopbackGain;
            }

            lock (_sync)
            {
                return _loopbackGain;
            }
        }
    }

    public bool IsLoopbackUplinkPaused
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsLoopbackUplinkPaused;
            }

            lock (_sync)
            {
                return _loopbackUplinkPaused;
            }
        }
    }

    public float LoopbackAudioLevel
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LoopbackAudioLevel;
            }

            lock (_sync)
            {
                return _isDeafened || _loopbackMode == LoopbackMode.Off ? 0f : _loopbackAudioLevel;
            }
        }
    }

    public LoopbackTelemetry? LoopbackTelemetry
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LoopbackTelemetry;
            }

            lock (_sync)
            {
                return _loopbackTelemetry;
            }
        }
    }

    public float LocalAudioLevel
    {
        get
        {
            if (_fallback is not null)
            {
                ParticipantState? local = _fallback.Participants.FirstOrDefault(p => p.IsLocal);
                return _fallback.ConnectionState == VoiceConnectionState.Disconnected
                    || _fallback.IsMuted
                    || _fallback.IsDeafened
                    || !_fallback.IsTransmitting
                    ? 0f
                    : SanitizeAudioLevel(local?.AudioLevel ?? 0f);
            }

            lock (_sync)
            {
                return _localAudioLevel;
            }
        }
    }

    public float LocalInputMonitorLevel
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LocalInputMonitorLevel;
            }

            lock (_sync)
            {
                return _connectionState == VoiceConnectionState.Disconnected ? 0f : _localInputMonitorLevel;
            }
        }
    }

    public float LocalInputMonitorDbfs
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LocalInputMonitorDbfs;
            }

            lock (_sync)
            {
                return _connectionState == VoiceConnectionState.Disconnected
                    ? MumboVoiceNative.MinMonitorDbfs
                    : _localInputMonitorDbfs;
            }
        }
    }

    public string? SelectedInputDeviceId
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.SelectedInputDeviceId;
            }

            lock (_sync)
            {
                return _selectedInputDeviceId;
            }
        }
    }

    public string? SelectedOutputDeviceId
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.SelectedOutputDeviceId;
            }

            lock (_sync)
            {
                return _selectedOutputDeviceId;
            }
        }
    }

    public AudioQualityProfile AudioQualityProfile
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.AudioQualityProfile;
            }

            lock (_sync)
            {
                return _audioQualityProfile;
            }
        }
    }

    public uint AudioBitrateBps
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.AudioBitrateBps;
            }

            lock (_sync)
            {
                return _audioBitrateBps;
            }
        }
    }

    public bool HiResAudioEnabled
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.HiResAudioEnabled;
            }

            lock (_sync)
            {
                return _hiResAudioEnabled;
            }
        }
    }

    public bool AutoGainControlEnabled
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.AutoGainControlEnabled;
            }

            lock (_sync)
            {
                return _autoGainControlEnabled;
            }
        }
    }

    public AudioRole AudioRole
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.AudioRole;
            }

            lock (_sync)
            {
                return _audioRole;
            }
        }
    }

    public AudioRoleStatus AudioRoleStatus
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.AudioRoleStatus;
            }

            lock (_sync)
            {
                return _audioRoleStatus;
            }
        }
    }

    public IReadOnlyList<ParticipantState> Participants
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.Participants;
            }

            lock (_sync)
            {
                return _nativeParticipants;
            }
        }
    }

    public event EventHandler? StateChanged;

    public event EventHandler<ChannelSwitchStatus>? SwitchStatusChanged;

    public ChannelSwitchStatus ChannelSwitchStatus
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ChannelSwitchStatus;
            }

            lock (_sync)
            {
                return _switchStatus;
            }
        }
    }

    public async Task<ulong> BeginChannelSwitchAsync(
        string targetChannelId,
        string targetRoomName,
        string? targetServerUrl,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return await _fallback.BeginChannelSwitchAsync(
                targetChannelId,
                targetRoomName,
                targetServerUrl,
                cancellationToken).ConfigureAwait(false);
        }

        if (string.IsNullOrWhiteSpace(targetChannelId) || string.IsNullOrWhiteSpace(targetRoomName))
        {
            return 0UL;
        }

        ulong gen = 0UL;
        ChannelSwitchStatus? updatedStatus = null;
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                if (!_warmSwitchSupported || _handle == nint.Zero)
                {
                    return;
                }

                try
                {
                    gen = _switchBeginNative(_handle, targetChannelId, targetRoomName, targetServerUrl);
                }
                catch (EntryPointNotFoundException)
                {
                    _warmSwitchSupported = false;
                    return;
                }

                if (gen == 0UL)
                {
                    return;
                }

                _activeSwitchGeneration = gen;
                _localNextSwitchGeneration = Math.Max(_localNextSwitchGeneration, gen);
                bool sameServer = _connectionState != VoiceConnectionState.Disconnected
                    && ChannelSwitchStatus.IsSameServerOrigin(_activeServerUrl, targetServerUrl);
                updatedStatus = ReadSwitchStatusLocked() ?? new ChannelSwitchStatus(
                    Phase: ChannelSwitchPhase.RequestingToken,
                    SwitchGeneration: gen,
                    Progress: ChannelSwitchPhase.RequestingToken.GetDefaultProgress(),
                    TargetChannelId: targetChannelId,
                    TargetRoomName: targetRoomName,
                    WarmAudioRetained: false,
                    SameServer: sameServer,
                    Error: null,
                    UpdatedAtMs: (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                _switchStatus = updatedStatus;
            }
        }, cancellationToken).ConfigureAwait(false);

        if (updatedStatus is not null)
        {
            RaiseSwitchStatusChanged(updatedStatus);
        }

        return gen;
    }

    /// <summary>
    /// Elapsed milliseconds of the most recent media connect or warm channel switch attempt.
    /// Null before the first connect attempt.
    /// </summary>
    public double? LastMediaConnectMs
    {
        get
        {
            double value = Volatile.Read(ref _lastMediaConnectMs);
            return double.IsFinite(value) && value >= 0d ? value : null;
        }
    }

    /// <summary>
    /// Optional timing hook invoked after a media connect attempt with <c>(operation, elapsedMs)</c>
    /// where <c>operation</c> is <c>"connect"</c> or <c>"warm_switch"</c>. Never receives tokens or URLs.
    /// </summary>
    public Action<string, double>? MediaConnectTimingHook
    {
        get => Volatile.Read(ref _mediaConnectTimingHook);
        set => Volatile.Write(ref _mediaConnectTimingHook, value);
    }

    private void RecordMediaConnectTiming(string operation, long startTimestamp)
    {
        double elapsedMs = Math.Max(0d, System.Diagnostics.Stopwatch.GetElapsedTime(startTimestamp).TotalMilliseconds);
        Volatile.Write(ref _lastMediaConnectMs, elapsedMs);
        try
        {
            Volatile.Read(ref _mediaConnectTimingHook)?.Invoke(operation, elapsedMs);
        }
        catch
        {
            // Timing observers must never interfere with media transport operations.
        }
    }

    public async Task<bool> ConnectChannelSwitchAsync(
        ulong generation,
        JoinTokenResponse token,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(token);
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            long fallbackStartTs = System.Diagnostics.Stopwatch.GetTimestamp();
            bool fallbackCommitted = await _fallback.ConnectChannelSwitchAsync(generation, token, cancellationToken)
                .ConfigureAwait(false);
            if (fallbackCommitted)
            {
                RecordMediaConnectTiming("warm_switch", fallbackStartTs);
            }

            return fallbackCommitted;
        }

        bool useLegacyFallback = false;
        bool coldCrossOriginTeardown = false;
        string? tokenJson = null;
        ChannelSwitchStatus? connectingStatus = null;
        CancellationTokenSource? coldPollCts = null;
        Task? coldPollTask = null;
        lock (_sync)
        {
            ThrowIfDisposed();
            if (!_warmSwitchSupported || _handle == nint.Zero || generation == 0UL)
            {
                useLegacyFallback = true;
            }
            else if (generation != _activeSwitchGeneration)
            {
                return false;
            }
            else
            {
                bool hasOrigin = _connectionState != VoiceConnectionState.Disconnected
                    && !string.IsNullOrWhiteSpace(_activeServerUrl);
                bool sameServer = hasOrigin
                    && ChannelSwitchStatus.IsSameServerOrigin(_activeServerUrl, token.Url);
                if (hasOrigin && !sameServer)
                {
                    // Cross-origin switches MUST perform cold teardown and fresh connect.
                    coldCrossOriginTeardown = true;
                    _activeSwitchGeneration = 0;
                    (coldPollCts, coldPollTask) = DetachPollingLocked();
                    DisconnectStreamRoomLocked();
                    _ = _disconnectHandler is not null
                        ? _disconnectHandler()
                        : _disconnectNative(_handle);
                    _connectionState = VoiceConnectionState.Disconnected;
                    _activeChannelId = null;
                    _activeRoomName = null;
                    _activeServerUrl = null;
                    _localIdentity = null;
                    _isTransmitting = false;
                    _localAudioLevel = 0f;
                    _lastSnapshotJson = null;
                    _nativeParticipants = [];
                    connectingStatus = new ChannelSwitchStatus(
                        Phase: ChannelSwitchPhase.ConnectingMedia,
                        SwitchGeneration: generation,
                        Progress: Math.Max(_switchStatus.Progress, ChannelSwitchPhase.ConnectingMedia.GetDefaultProgress()),
                        TargetChannelId: token.ChannelId,
                        TargetRoomName: token.RoomName,
                        WarmAudioRetained: false,
                        SameServer: false,
                        Error: null,
                        UpdatedAtMs: (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                    _switchStatus = connectingStatus;
                }
                else
                {
                    tokenJson = BuildConnectPayloadJson(token);
                    connectingStatus = _switchStatus with
                    {
                        Phase = ChannelSwitchPhase.ConnectingMedia,
                        SwitchGeneration = generation,
                        Progress = Math.Max(_switchStatus.Progress, ChannelSwitchPhase.ConnectingMedia.GetDefaultProgress()),
                        TargetChannelId = token.ChannelId,
                        TargetRoomName = token.RoomName,
                        SameServer = sameServer,
                        Error = null,
                        UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                    };
                    _switchStatus = connectingStatus;
                }
            }
        }

        if (coldCrossOriginTeardown)
        {
            CancelAndDisposeWhenDone(coldPollCts, coldPollTask);
            if (connectingStatus is not null)
            {
                RaiseSwitchStatusChanged(connectingStatus);
            }

            try
            {
                await ConnectAsync(token, cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                ChannelSwitchStatus? failedStatus = null;
                lock (_sync)
                {
                    failedStatus = new ChannelSwitchStatus(
                        Phase: ChannelSwitchPhase.Failed,
                        SwitchGeneration: generation,
                        Progress: _switchStatus.Progress,
                        TargetChannelId: token.ChannelId,
                        TargetRoomName: token.RoomName,
                        WarmAudioRetained: false,
                        SameServer: false,
                        Error: ChannelSwitchStatus.SanitizeError(ex.Message),
                        UpdatedAtMs: (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                    _switchStatus = failedStatus;
                }

                RaiseSwitchStatusChanged(failedStatus);
                throw;
            }

            lock (_sync)
            {
                _switchStatus = new ChannelSwitchStatus(
                    Phase: ChannelSwitchPhase.Ready,
                    SwitchGeneration: generation,
                    Progress: 1.0f,
                    TargetChannelId: token.ChannelId,
                    TargetRoomName: token.RoomName,
                    WarmAudioRetained: false,
                    SameServer: false,
                    Error: null,
                    UpdatedAtMs: (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                connectingStatus = _switchStatus;
            }

            if (connectingStatus is not null)
            {
                RaiseSwitchStatusChanged(connectingStatus);
            }

            return true;
        }

        if (useLegacyFallback)
        {
            await ConnectAsync(token, cancellationToken).ConfigureAwait(false);
            return true;
        }

        if (connectingStatus is not null)
        {
            RaiseSwitchStatusChanged(connectingStatus);
        }

        bool committed = false;
        bool fallbackAfterMissingEntryPoint = false;
        ChannelSwitchStatus? finalStatus = null;
        CancellationTokenSource? staleCts = null;
        Task? staleTask = null;
        long connectStartTs = System.Diagnostics.Stopwatch.GetTimestamp();

        try
        {
            await Task.Run(() =>
            {
                cancellationToken.ThrowIfCancellationRequested();
                lock (_sync)
                {
                    ThrowIfDisposed();
                    if (generation != _activeSwitchGeneration)
                    {
                        committed = false;
                        return;
                    }

                    int code;
                    try
                    {
                        // Warm-switch path: intentionally NO synchronous _disconnectNative before connecting.
                        code = _switchConnectNative(_handle, generation, tokenJson!);
                    }
                    catch (EntryPointNotFoundException)
                    {
                        _warmSwitchSupported = false;
                        _activeSwitchGeneration = 0;
                        fallbackAfterMissingEntryPoint = true;
                        return;
                    }

                    if (code != 0)
                    {
                        string rawError = ExtractNativeLastErrorLocked()
                            ?? $"mumbo_voice_switch_connect failed with code {code}.";
                        string safeError = ChannelSwitchStatus.SanitizeError(rawError);
                        ChannelSwitchStatus? nativeSnap = ReadSwitchStatusLocked();
                        finalStatus = nativeSnap is { Phase: ChannelSwitchPhase.Failed }
                            ? nativeSnap
                            : _switchStatus with
                            {
                                Phase = ChannelSwitchPhase.Failed,
                                Error = safeError,
                                WarmAudioRetained = false,
                                UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                            };
                        _switchStatus = finalStatus;
                        if (_activeSwitchGeneration == generation)
                        {
                            _activeSwitchGeneration = 0;
                        }

                        TrySyncFromNativeStateLocked(allowDisconnect: true, out _, out _);
                        throw new InvalidOperationException(safeError);
                    }

                    ChannelSwitchStatus? postSnap = ReadSwitchStatusLocked();
                    if (postSnap is not null)
                    {
                        bool superseded = postSnap.SwitchGeneration != 0 && postSnap.SwitchGeneration != generation;
                        bool cancelledOrFailed = postSnap.Phase is ChannelSwitchPhase.Idle or ChannelSwitchPhase.Failed;
                        if (superseded || cancelledOrFailed)
                        {
                            // Cancelled or superseded natively while connecting; leave active room untouched.
                            if (!superseded && _activeSwitchGeneration == generation)
                            {
                                _activeSwitchGeneration = 0;
                                _switchStatus = postSnap;
                                finalStatus = postSnap;
                            }

                            committed = false;
                            return;
                        }
                    }

                    bool sameServer = _connectionState != VoiceConnectionState.Disconnected
                        && ChannelSwitchStatus.IsSameServerOrigin(_activeServerUrl, token.Url);
                    if (ShouldTeardownStreamRoomOnSwitchLocked(sameServer, token))
                    {
                        DisconnectStreamRoomLocked();
                    }

                    _connectionState = VoiceConnectionState.Connected;
                    _activeChannelId = token.ChannelId;
                    _activeRoomName = token.RoomName;
                    _activeServerUrl = token.Url;
                    _hasRoomAudioPolicy = token.AudioProfile is not null || token.AudioPreset is not null;
                    _localIdentity = token.Identity;
                    _isPttActive = false;
                    _isPostVadGateOpen = false;
                    _localMicPreviewActive = false;
                    _localMicPreviewLevel = 0f;
                    _isMixTrackPlayoutMuted = false;
                    ResetStaleRoomE2eeIfTargetNonE2eeLocked(token);
                    ApplyTokenAudioMixMetadataLocked(token);
                    _lastSnapshotJson = null;
                    _nativeParticipants =
                    [
                        new ParticipantState(
                            Identity: token.Identity,
                            DisplayName: string.IsNullOrWhiteSpace(token.DisplayName) ? token.Identity : token.DisplayName,
                            IsSpeaking: false,
                            IsMuted: _isMuted,
                            IsDeafened: _isDeafened,
                            IsLocal: true),
                    ];

                    TrySyncFromNativeStateLocked(allowDisconnect: false, out _, out _);
                    _ = TryRefreshAudioMixStatusLocked();
                    if (!TryRefreshAudioRoleStatusLocked())
                    {
                        _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                    }
                    (staleCts, staleTask) = StartPollingLocked();

                    finalStatus = postSnap is { SwitchGeneration: var g } && g == generation
                        ? postSnap with
                        {
                            Phase = ChannelSwitchPhase.Ready,
                            Progress = 1.0f,
                        }
                        : new ChannelSwitchStatus(
                            Phase: ChannelSwitchPhase.Ready,
                            SwitchGeneration: generation,
                            Progress: 1.0f,
                            TargetChannelId: token.ChannelId,
                            TargetRoomName: token.RoomName,
                            WarmAudioRetained: sameServer,
                            SameServer: sameServer,
                            Error: null,
                            UpdatedAtMs: (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                    _switchStatus = finalStatus;
                    if (_activeSwitchGeneration == generation)
                    {
                        _activeSwitchGeneration = 0;
                    }

                    committed = true;
                }
            }, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            lock (_sync)
            {
                _isMixTrackPlayoutMuted = false;
            }

            CancelAndDisposeWhenDone(staleCts, staleTask);
            if (finalStatus is not null)
            {
                RaiseSwitchStatusChanged(finalStatus);
            }

            throw;
        }

        CancelAndDisposeWhenDone(staleCts, staleTask);

        if (fallbackAfterMissingEntryPoint)
        {
            await ConnectAsync(token, cancellationToken).ConfigureAwait(false);
            return true;
        }

        if (finalStatus is not null)
        {
            RaiseSwitchStatusChanged(finalStatus);
        }

        if (committed)
        {
            RecordMediaConnectTiming("warm_switch", connectStartTs);
            RaiseStateChanged();
        }

        return committed;
    }

    public async Task CancelChannelSwitchAsync(ulong generation = 0, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.CancelChannelSwitchAsync(generation, cancellationToken).ConfigureAwait(false);
            return;
        }

        ChannelSwitchStatus? updatedStatus = null;
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                if (_warmSwitchSupported && _handle != nint.Zero)
                {
                    try
                    {
                        _ = _switchCancelNative(_handle, generation);
                    }
                    catch (EntryPointNotFoundException)
                    {
                        _warmSwitchSupported = false;
                    }
                }

                if (_activeSwitchGeneration != 0 && (generation == 0 || generation == _activeSwitchGeneration))
                {
                    _activeSwitchGeneration = 0;
                    updatedStatus = ChannelSwitchStatus.Idle with
                    {
                        SwitchGeneration = _localNextSwitchGeneration,
                        UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                    };
                    _switchStatus = updatedStatus;
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        if (updatedStatus is not null)
        {
            RaiseSwitchStatusChanged(updatedStatus);
        }
    }

    /// <summary>
    /// Attempts to initialize the native <c>mumbo_voice</c> handle and falls back to
    /// <see cref="MockVoiceTransport"/> if the native library is unavailable.
    /// </summary>
    public static NativeVoiceTransport CreateDefault()
    {
        try
        {
            nint handle = MumboVoiceNative.CreateHandle();
            if (handle != nint.Zero)
            {
                return new NativeVoiceTransport(handle);
            }
        }
        catch (DllNotFoundException)
        {
            // Native voice library is not present; fall back to in-memory transport.
        }
        catch (BadImageFormatException)
        {
            // Architecture mismatch while probing native library; fall back safely.
        }
        catch (EntryPointNotFoundException)
        {
            // Incompatible native ABI; fall back safely.
        }

        return new NativeVoiceTransport(new MockVoiceTransport());
    }

    public async Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(token);
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            long fallbackStartTs = System.Diagnostics.Stopwatch.GetTimestamp();
            await ConnectFallbackAsync(_fallback, token, cancellationToken).ConfigureAwait(false);
            RecordMediaConnectTiming("connect", fallbackStartTs);
            return;
        }

        CancellationTokenSource? previousCts = null;
        Task? previousTask = null;
        bool disconnectedPrevious = false;
        long connectStartTs = System.Diagnostics.Stopwatch.GetTimestamp();
        try
        {
            await Task.Run(() =>
            {
                cancellationToken.ThrowIfCancellationRequested();
                lock (_sync)
                {
                    ThrowIfDisposed();
                    if (_connectionState != VoiceConnectionState.Disconnected)
                    {
                        (previousCts, previousTask) = DetachPollingLocked();
                        DisconnectStreamRoomLocked();
                        _ = _disconnectHandler is not null
                            ? _disconnectHandler()
                            : _disconnectNative(_handle);
                        _connectionState = VoiceConnectionState.Disconnected;
                        _activeChannelId = null;
                        _activeRoomName = null;
                        _activeServerUrl = null;
                        _localIdentity = null;
                        _isTransmitting = false;
                        _localAudioLevel = 0f;
                        _lastSnapshotJson = null;
                        _nativeParticipants = [];
                        disconnectedPrevious = true;
                    }

                    string tokenJson = BuildConnectPayloadJson(token);
                    int code = _connectHandler is not null
                        ? _connectHandler(token)
                        : _connectNative(_handle, tokenJson);
                    if (code != 0)
                    {
                        throw new InvalidOperationException($"mumbo_voice_connect failed with code {code}.");
                    }

                    _connectionState = VoiceConnectionState.Connected;
                    _activeChannelId = token.ChannelId;
                    _activeRoomName = token.RoomName;
                    _activeServerUrl = token.Url;
                    _hasRoomAudioPolicy = token.AudioProfile is not null || token.AudioPreset is not null;
                    _localIdentity = token.Identity;
                    _isPttActive = false;
                    _isPostVadGateOpen = false;
                    _localMicPreviewActive = false;
                    _localMicPreviewLevel = 0f;
                    _isMixTrackPlayoutMuted = false;
                    ResetStaleRoomE2eeIfTargetNonE2eeLocked(token);
                    ApplyTokenAudioMixMetadataLocked(token);
                    _nativeParticipants =
                    [
                        new ParticipantState(
                            Identity: token.Identity,
                            DisplayName: string.IsNullOrWhiteSpace(token.DisplayName) ? token.Identity : token.DisplayName,
                            IsSpeaking: false,
                            IsMuted: _isMuted,
                            IsDeafened: _isDeafened,
                            IsLocal: true),
                    ];

                    TrySyncFromNativeStateLocked(allowDisconnect: false, out _, out _);
                    _ = TryRefreshAudioMixStatusLocked();
                    if (!TryRefreshAudioRoleStatusLocked())
                    {
                        _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                    }
                    (CancellationTokenSource? staleCts, Task? staleTask) = StartPollingLocked();
                    if (staleCts is not null || staleTask is not null)
                    {
                        CancelAndDisposeWhenDone(staleCts, staleTask);
                    }
                }
            }, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            lock (_sync)
            {
                _isMixTrackPlayoutMuted = false;
            }

            CancelAndDisposeWhenDone(previousCts, previousTask);
            if (disconnectedPrevious)
            {
                RaiseStateChanged();
            }

            throw;
        }

        CancelAndDisposeWhenDone(previousCts, previousTask);
        RecordMediaConnectTiming("connect", connectStartTs);
        RaiseStateChanged();
    }

    private async Task ConnectFallbackAsync(
        IVoiceTransport fallback,
        JoinTokenResponse token,
        CancellationToken cancellationToken)
    {
        if (fallback.ConnectionState != VoiceConnectionState.Disconnected)
        {
            await fallback.DisconnectAsync(cancellationToken).ConfigureAwait(false);
        }

        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();
        await fallback.ConnectAsync(token, cancellationToken).ConfigureAwait(false);
    }

    public async Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.DisconnectAsync(cancellationToken).ConfigureAwait(false);
            return;
        }

        CancellationTokenSource? pollCts = null;
        Task? pollTask = null;
        ChannelSwitchStatus? resetSwitchStatus = null;
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                if (_warmSwitchSupported && _handle != nint.Zero && _activeSwitchGeneration != 0)
                {
                    try
                    {
                        _ = _switchCancelNative(_handle, 0);
                    }
                    catch (EntryPointNotFoundException)
                    {
                        _warmSwitchSupported = false;
                    }
                }

                if (_activeSwitchGeneration != 0 || !_switchStatus.IsIdle)
                {
                    _activeSwitchGeneration = 0;
                    resetSwitchStatus = ChannelSwitchStatus.Idle with
                    {
                        SwitchGeneration = _localNextSwitchGeneration,
                        UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                    };
                    _switchStatus = resetSwitchStatus;
                }

                (pollCts, pollTask) = DetachPollingLocked();
                DisconnectStreamRoomLocked();
                _ = _disconnectHandler is not null
                    ? _disconnectHandler()
                    : _disconnectNative(_handle);
                _connectionState = VoiceConnectionState.Disconnected;
                _activeChannelId = null;
                _activeRoomName = null;
                _activeServerUrl = null;
                _activeStreamServerUrl = null;
                _streamRoomStatus = StreamRoomStatusSnapshot.Disconnected;
                _localIdentity = null;
                _isTransmitting = false;
                _isPttActive = false;
                _isPostVadGateOpen = false;
                _localMicPreviewActive = false;
                _localMicPreviewLevel = 0f;
                _localAudioLevel = 0f;
                _activeAecMode = ActiveAecMode.None;
                _e2eeStatus = E2eeStatusSnapshot.Disabled;
                ResetAudioMixTrackingLocked();
                if (!TryRefreshAudioRoleStatusLocked())
                {
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                }
                _lastSnapshotJson = null;
                _nativeParticipants = [];
            }
        }, cancellationToken).ConfigureAwait(false);

        await StopPollingAsync(pollCts, pollTask).ConfigureAwait(false);
        if (resetSwitchStatus is not null)
        {
            RaiseSwitchStatusChanged(resetSwitchStatus);
        }

        RaiseStateChanged();
    }

    public async Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.SetMutedAsync(muted, cancellationToken).ConfigureAwait(false);
            return;
        }

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = _setMutedHandler is not null
                    ? _setMutedHandler(muted)
                    : MumboVoiceNative.SetMuted(_handle, muted);
                if (code != 0)
                {
                    throw new InvalidOperationException($"mumbo_voice_set_muted failed with code {code}.");
                }

                _isMuted = muted;
                if (muted)
                {
                    _isTransmitting = false;
                    _isPttActive = false;
                    _isPostVadGateOpen = false;
                    _localAudioLevel = 0f;
                }

                _lastSnapshotJson = null;
                UpdateLocalParticipantLocked();
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.SetDeafenedAsync(deafened, cancellationToken).ConfigureAwait(false);
            return;
        }

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = _setDeafenedHandler is not null
                    ? _setDeafenedHandler(deafened)
                    : MumboVoiceNative.SetDeafened(_handle, deafened);
                if (code != 0)
                {
                    throw new InvalidOperationException($"mumbo_voice_set_deafened failed with code {code}.");
                }

                _isDeafened = deafened;
                if (deafened)
                {
                    _isMuted = true;
                    _isTransmitting = false;
                    _isPttActive = false;
                    _isPostVadGateOpen = false;
                    _localAudioLevel = 0f;
                }

                _lastSnapshotJson = null;
                UpdateLocalParticipantLocked();
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.SetTransmittingAsync(transmitting, cancellationToken).ConfigureAwait(false);
            return;
        }

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                bool effective = transmitting && !_isMuted && !_isDeafened;
                int code = _setTransmittingHandler is not null
                    ? _setTransmittingHandler(effective)
                    : MumboVoiceNative.SetTransmitting(_handle, effective);
                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    string message = string.IsNullOrWhiteSpace(detail)
                        ? $"mumbo_voice_set_transmitting failed with code {code}."
                        : $"mumbo_voice_set_transmitting failed (code {code}): {detail}";
                    throw new InvalidOperationException(message);
                }

                _isTransmitting = effective;
                if (!effective)
                {
                    _isPostVadGateOpen = false;
                    _localAudioLevel = 0f;
                }

                _lastSnapshotJson = null;
                UpdateLocalParticipantLocked();
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task SetLoopbackLocalAsync(bool enabled, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.SetLoopbackLocalAsync(enabled, cancellationToken).ConfigureAwait(false);
            return;
        }

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = MumboVoiceNative.SetLoopbackLocal(_handle, enabled);
                if (code != 0)
                {
                    throw new InvalidOperationException($"mumbo_voice_set_loopback_local failed with code {code}.");
                }

                if (enabled)
                {
                    _loopbackMode = LoopbackMode.Local;
                    _loopbackUplinkPaused = true;
                    _isTransmitting = false;
                    _isPttActive = false;
                    _isPostVadGateOpen = false;
                    _localAudioLevel = 0f;
                    _loopbackTelemetry = null;
                    UpdateLocalParticipantLocked();
                }
                else if (_loopbackMode == LoopbackMode.Local)
                {
                    _loopbackMode = LoopbackMode.Off;
                    _loopbackUplinkPaused = false;
                    _loopbackAudioLevel = 0f;
                    _loopbackTelemetry = null;
                }

                _lastSnapshotJson = null;
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task StartServerLoopbackAsync(LoopbackSessionResponse session, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(session);
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.StartServerLoopbackAsync(session, cancellationToken).ConfigureAwait(false);
            return;
        }

        string paramsJson = JsonSerializer.Serialize(new
        {
            session_id = session.SessionId,
            room_name = session.RoomName,
            url = session.Url,
            publisher_token = session.PublisherToken,
            subscriber_token = session.SubscriberToken,
            publisher_identity = session.PublisherIdentity,
            subscriber_identity = session.SubscriberIdentity,
            audio_profile = session.AudioProfile,
        });

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = MumboVoiceNative.StartServerLoopback(_handle, paramsJson);
                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    throw new InvalidOperationException(
                        string.IsNullOrWhiteSpace(detail)
                            ? $"mumbo_voice_start_server_loopback failed with code {code}."
                            : $"mumbo_voice_start_server_loopback failed (code {code}): {detail}");
                }

                _loopbackMode = LoopbackMode.Server;
                _loopbackUplinkPaused = true;
                _isTransmitting = false;
                _isPttActive = false;
                _isPostVadGateOpen = false;
                _localAudioLevel = 0f;
                _loopbackTelemetry = new LoopbackTelemetry(
                    AudioCodec: "opus",
                    AudioProfile: session.AudioProfile);
                UpdateLocalParticipantLocked();
                _lastSnapshotJson = null;
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task StopLoopbackAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.StopLoopbackAsync(cancellationToken).ConfigureAwait(false);
            return;
        }

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = MumboVoiceNative.StopLoopback(_handle);
                if (code != 0)
                {
                    throw new InvalidOperationException($"mumbo_voice_stop_loopback failed with code {code}.");
                }

                _loopbackMode = LoopbackMode.Off;
                _loopbackUplinkPaused = false;
                _loopbackAudioLevel = 0f;
                _loopbackTelemetry = null;
                _lastSnapshotJson = null;
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task SetLoopbackGainAsync(double gain, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.SetLoopbackGainAsync(gain, cancellationToken).ConfigureAwait(false);
            return;
        }

        double clamped = LoopbackDefaults.ClampGain(gain);
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = MumboVoiceNative.SetLoopbackGain(_handle, (float)clamped);
                if (code != 0)
                {
                    throw new InvalidOperationException($"mumbo_voice_set_loopback_gain failed with code {code}.");
                }

                _loopbackGain = clamped;
                _lastSnapshotJson = null;
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public void SetTransmitMode(TransmitMode mode)
    {
        lock (_sync)
        {
            _transmitMode = mode;
            if (mode != TransmitMode.PushToTalk)
            {
                _isPttActive = false;
            }
            UpdateLocalParticipantLocked();
        }
        RaiseStateChanged();
    }

    public async Task StartLocalMicPreviewAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.StartLocalMicPreviewAsync(cancellationToken).ConfigureAwait(false);
            return;
        }

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = _startLocalMicPreviewNative(_handle);
                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    throw new InvalidOperationException(
                        string.IsNullOrWhiteSpace(detail)
                            ? $"mumbo_voice_start_local_mic_preview failed with code {code}."
                            : $"mumbo_voice_start_local_mic_preview failed (code {code}): {detail}");
                }

                _localMicPreviewActive = _isLocalMicPreviewActiveNative(_handle);
                _lastSnapshotJson = null;
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task StopLocalMicPreviewAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.StopLocalMicPreviewAsync(cancellationToken).ConfigureAwait(false);
            return;
        }

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = _stopLocalMicPreviewNative(_handle);
                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    throw new InvalidOperationException(
                        string.IsNullOrWhiteSpace(detail)
                            ? $"mumbo_voice_stop_local_mic_preview failed with code {code}."
                            : $"mumbo_voice_stop_local_mic_preview failed (code {code}): {detail}");
                }

                _localMicPreviewActive = _isLocalMicPreviewActiveNative(_handle);
                if (!_localMicPreviewActive)
                {
                    _localMicPreviewLevel = 0f;
                }

                _lastSnapshotJson = null;
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public AudioDeviceList ListAudioDevices()
    {
        if (_fallback is not null)
        {
            return _fallback.ListAudioDevices();
        }

        lock (_sync)
        {
            if (_disposed)
            {
                return AudioDeviceList.Empty;
            }

            string? json = _listAudioDevicesNative(_handle);
            if (!TryParseAudioDeviceList(json, out AudioDeviceList list))
            {
                return new AudioDeviceList(
                    Inputs: [],
                    Outputs: [],
                    SelectedInputId: _selectedInputDeviceId,
                    SelectedOutputId: _selectedOutputDeviceId);
            }

            _selectedInputDeviceId = list.SelectedInputId;
            _selectedOutputDeviceId = list.SelectedOutputId;
            return list;
        }
    }

    /// <summary>
    /// Asynchronously enumerates available audio input and output devices off the caller thread
    /// so WinUI 3 STA UI threads are never blocked by native COM/WASAPI calls.
    /// </summary>
    public Task<AudioDeviceList> ListAudioDevicesAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return Task.Run(ListAudioDevices, cancellationToken);
    }

    public async Task SetInputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await Task.Run(
                () => _fallback.SetInputDeviceAsync(deviceId, cancellationToken),
                cancellationToken).ConfigureAwait(false);
            return;
        }

        string? normalized = AudioDeviceInfo.IsSystemDefaultSelection(deviceId) ? null : deviceId!.Trim();
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = _setInputDeviceNative(_handle, normalized);
                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    string message = string.IsNullOrWhiteSpace(detail)
                        ? $"mumbo_voice_set_input_device failed with code {code}."
                        : $"mumbo_voice_set_input_device failed (code {code}): {detail}";
                    throw new InvalidOperationException(message);
                }

                _selectedInputDeviceId = normalized;
                if (!TryRefreshAudioRoleStatusLocked())
                {
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task SetOutputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await Task.Run(
                () => _fallback.SetOutputDeviceAsync(deviceId, cancellationToken),
                cancellationToken).ConfigureAwait(false);
            return;
        }

        string? normalized = AudioDeviceInfo.IsSystemDefaultSelection(deviceId) ? null : deviceId!.Trim();
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = _setOutputDeviceNative(_handle, normalized);
                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    string message = string.IsNullOrWhiteSpace(detail)
                        ? $"mumbo_voice_set_output_device failed with code {code}."
                        : $"mumbo_voice_set_output_device failed (code {code}): {detail}";
                    throw new InvalidOperationException(message);
                }

                _selectedOutputDeviceId = normalized;
                if (!TryRefreshAudioRoleStatusLocked())
                {
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task SetAudioQualityAsync(
        uint targetBitrateBps,
        bool hiResAudio,
        bool postVadAgcEnabled,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.SetAudioQualityAsync(
                targetBitrateBps,
                hiResAudio,
                postVadAgcEnabled,
                cancellationToken).ConfigureAwait(false);
            return;
        }

        uint nativeBitrate = targetBitrateBps == 0
            ? 0u
            : AudioQualityDefaults.ClampBitrateBps(targetBitrateBps);
        uint storedBitrate = nativeBitrate == 0
            ? AudioQualityDefaults.DefaultBitrateBps
            : nativeBitrate;
        bool effectivePostVadAgc = !hiResAudio && postVadAgcEnabled;

        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                int code = _setAudioQualityNative(_handle, nativeBitrate, hiResAudio, effectivePostVadAgc);
                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    string message = string.IsNullOrWhiteSpace(detail)
                        ? $"mumbo_voice_set_audio_quality failed with code {code}."
                        : $"mumbo_voice_set_audio_quality failed (code {code}): {detail}";
                    throw new InvalidOperationException(message);
                }

                _audioBitrateBps = storedBitrate;
                _hiResAudioEnabled = hiResAudio;
                _autoGainControlEnabled = postVadAgcEnabled;
                _audioQualityProfile = AudioQualityDefaults.InferProfile(storedBitrate, hiResAudio);
                _hasLocalAudioQualityOverride = true;
                if (hiResAudio)
                {
                    _activeAecMode = ActiveAecMode.None;
                }
                if (!TryRefreshAudioRoleStatusLocked())
                {
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    public async Task SetAudioRoleAsync(AudioRole role, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.SetAudioRoleAsync(role, cancellationToken).ConfigureAwait(false);
            return;
        }

        string wireRole = AudioRoleDefaults.ToWireName(role);
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                ThrowIfDisposed();
                if (!_audioRoleSupported)
                {
                    _audioRole = role;
                    _hasLocalAudioRoleOverride = true;
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                    return;
                }

                int code;
                try
                {
                    code = _setAudioRoleNative(_handle, wireRole);
                }
                catch (EntryPointNotFoundException)
                {
                    _audioRoleSupported = false;
                    _audioRole = role;
                    _hasLocalAudioRoleOverride = true;
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                    return;
                }
                catch (DllNotFoundException)
                {
                    _audioRoleSupported = false;
                    _audioRole = role;
                    _hasLocalAudioRoleOverride = true;
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                    return;
                }

                if (code != 0)
                {
                    string? detail = ExtractNativeLastErrorLocked();
                    string message = string.IsNullOrWhiteSpace(detail)
                        ? $"mumbo_voice_set_audio_role failed with code {code}."
                        : $"mumbo_voice_set_audio_role failed (code {code}): {detail}";
                    throw new InvalidOperationException(message);
                }

                _audioRole = role;
                _hasLocalAudioRoleOverride = true;
                _lastSnapshotJson = null;
                if (!TryRefreshAudioRoleStatusLocked())
                {
                    _audioRoleStatus = BuildFallbackAudioRoleStatusLocked();
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
    }

    private bool TryRefreshAudioRoleStatusLocked()
    {
        if (!_audioRoleSupported || _handle == nint.Zero)
        {
            return false;
        }

        string? json;
        try
        {
            json = _audioRoleStatusJsonNative(_handle);
        }
        catch (EntryPointNotFoundException)
        {
            _audioRoleSupported = false;
            return false;
        }
        catch (DllNotFoundException)
        {
            _audioRoleSupported = false;
            return false;
        }

        if (!AudioRoleStatus.TryParseJson(json, out AudioRoleStatus? parsed) || parsed is null)
        {
            return false;
        }

        if (!_hasLocalAudioRoleOverride)
        {
            _audioRole = parsed.AudioRole;
        }

        _activeAecMode = parsed.ActiveAecMode;
        _audioRoleStatus = parsed;
        return true;
    }

    private AudioRoleStatus BuildFallbackAudioRoleStatusLocked()
    {
        bool effectiveEc = !_hiResAudioEnabled;
        ActiveAecMode resolvedAec = _connectionState == VoiceConnectionState.Disconnected || !effectiveEc
            ? ActiveAecMode.None
            : (_activeAecMode == ActiveAecMode.Hardware ? ActiveAecMode.Hardware : ActiveAecMode.SoftwareAec3);
        bool pinned = AudioRoleDefaults.IsWasapiEndpointId(_selectedInputDeviceId)
            || AudioRoleDefaults.IsWasapiEndpointId(_selectedOutputDeviceId);
        string mechanism = _audioRole == AudioRole.SystemCallMode
            ? "system_call_mode"
            : (pinned ? "wasapi_endpoint_pinned" : "wasapi_default_unpinned");
        return new AudioRoleStatus(
            AudioRole: _audioRole,
            AppliedMechanism: mechanism,
            LinuxPreAdmEnvApplied: false,
            WindowsEndpointPinned: pinned,
            ActiveAecMode: resolvedAec,
            EffectiveEchoCancellation: effectiveEc);
    }

    /// <summary>
    /// Parses a JSON payload produced by <c>mumbo_voice_list_audio_devices_json</c>
    /// without throwing on malformed or partial input.
    /// </summary>
    internal static bool TryParseAudioDeviceList(string? json, out AudioDeviceList list)
    {
        list = AudioDeviceList.Empty;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(json);
        }
        catch (JsonException)
        {
            return false;
        }

        using (document)
        {
            JsonElement root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return false;
            }

            IReadOnlyList<AudioDeviceInfo> inputs = ReadAudioDeviceArray(root, "inputs", "input");
            IReadOnlyList<AudioDeviceInfo> outputs = ReadAudioDeviceArray(root, "outputs", "output");
            string? selectedInput = ReadOptionalString(root, "selected_input_id");
            string? selectedOutput = ReadOptionalString(root, "selected_output_id");
            list = new AudioDeviceList(inputs, outputs, selectedInput, selectedOutput);
            return true;
        }
    }

    private static IReadOnlyList<AudioDeviceInfo> ReadAudioDeviceArray(
        JsonElement root,
        string propertyName,
        string defaultKind)
    {
        if (!root.TryGetProperty(propertyName, out JsonElement array) || array.ValueKind != JsonValueKind.Array)
        {
            return [];
        }

        var devices = new List<AudioDeviceInfo>();
        foreach (JsonElement item in array.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object)
            {
                continue;
            }

            string? id = ReadOptionalString(item, "id");
            if (string.IsNullOrWhiteSpace(id))
            {
                continue;
            }

            string? rawName = ReadOptionalString(item, "name");
            string name = string.IsNullOrWhiteSpace(rawName) ? id : rawName;
            string kind = ReadOptionalString(item, "kind") ?? defaultKind;
            int index = item.TryGetProperty("index", out JsonElement idxEl) && idxEl.TryGetInt32(out int parsedIdx)
                ? parsedIdx
                : devices.Count;
            bool isDefault = ReadOptionalBool(item, "is_default");
            devices.Add(new AudioDeviceInfo(id, name, kind, index, isDefault));
        }

        return devices.AsReadOnly();
    }

    /// <summary>
    /// Returns the raw state JSON snapshot from the native handle, or <see langword="null"/>
    /// when running in fallback mode or after disposal.
    /// </summary>
    public string? GetNativeStateJson()
    {
        lock (_sync)
        {
            if (_disposed || _fallback is not null)
            {
                return null;
            }

            return ReadNativeStateJsonLocked();
        }
    }

    /// <summary>
    /// Synchronizes connection state and participants from the native state JSON snapshot.
    /// Returns <see langword="true"/> when observable state changed.
    /// </summary>
    internal bool SyncFromNativeState() => SyncFromNativeState(CancellationToken.None, out _);

    private bool SyncFromNativeState(CancellationToken cancellationToken, out bool remoteDisconnected)
    {
        bool changed;
        bool shouldStopPolling;
        CancellationTokenSource? pollCts = null;
        Task? pollTask = null;
        IReadOnlyList<AudioMixNativeAction> drainedAudioMixActions = [];

        lock (_sync)
        {
            if (_disposed || _fallback is not null || cancellationToken.IsCancellationRequested)
            {
                remoteDisconnected = false;
                return false;
            }

            TrySyncFromNativeStateLocked(allowDisconnect: true, out changed, out shouldStopPolling);
            if (!shouldStopPolling)
            {
                if (TryRefreshAudioMixStatusLocked())
                {
                    changed = true;
                }

                drainedAudioMixActions = DrainNativeAudioMixActionsLocked();
                if (drainedAudioMixActions.Count > 0)
                {
                    changed = true;
                }
            }
            else
            {
                ResetAudioMixTrackingLocked();
            }

            remoteDisconnected = shouldStopPolling && changed;
            if (shouldStopPolling)
            {
                (pollCts, pollTask) = DetachPollingLocked();
            }
        }

        if (shouldStopPolling)
        {
            CancelAndDisposeWhenDone(pollCts, pollTask);
        }

        if (drainedAudioMixActions.Count > 0)
        {
            RaiseAudioMixActionsAvailable(drainedAudioMixActions);
        }

        return changed;
    }

    /// <summary>
    /// Parses a JSON snapshot produced by <c>mumbo_voice_state_json</c> without throwing on
    /// malformed or unexpected payloads.
    /// </summary>
    internal static bool TryParseStateSnapshot(
        string? json,
        string? fallbackLocalIdentity,
        out NativeVoiceStateSnapshot? snapshot,
        TransmitMode transmitMode = TransmitMode.VoiceActivity,
        string? mixerIdentity = null)
    {
        snapshot = null;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(json);
        }
        catch (JsonException)
        {
            return false;
        }

        using (document)
        {
            JsonElement root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return false;
            }

            if (!root.TryGetProperty("state", out JsonElement stateElement)
                || !TryParseConnectionState(stateElement, out VoiceConnectionState connectionState))
            {
                return false;
            }

            string? roomName = ReadOptionalString(root, "room_name");
            string? channelId = ReadOptionalString(root, "channel_id");
            string? snapshotIdentity = ReadOptionalString(root, "identity");
            bool muted = ReadOptionalBool(root, "muted");
            bool deafened = ReadOptionalBool(root, "deafened");
            bool transmitting = ReadOptionalBool(root, "transmitting");
            bool pttActive = ReadOptionalBool(root, "ptt_active");
            bool localMicPreviewActive = ReadOptionalBool(root, "local_mic_preview_active");
            float rawLocalMicPreviewLevel = ReadOptionalFloat(root, "local_mic_preview_level");
            float localMicPreviewLevel = localMicPreviewActive ? rawLocalMicPreviewLevel : 0f;
            float rawLocalAudioLevel = ReadOptionalFloat(root, "local_audio_level");
            float localAudioLevel = connectionState == VoiceConnectionState.Disconnected
                || muted
                || deafened
                || !transmitting
                ? 0f
                : rawLocalAudioLevel;
            float rawMonitorLevel = ReadOptionalFloat(root, "local_input_monitor_level");
            float localInputMonitorLevel = connectionState == VoiceConnectionState.Disconnected
                ? 0f
                : SanitizeAudioLevel(rawMonitorLevel);
            float localInputMonitorDbfs = connectionState == VoiceConnectionState.Disconnected
                ? MumboVoiceNative.MinMonitorDbfs
                : ReadOptionalMonitorDbfs(root, "local_input_monitor_dbfs", localInputMonitorLevel);
            LoopbackMode loopbackMode = LoopbackDefaults.ParseWireName(ReadOptionalString(root, "loopback_mode"));
            string? audioProfileWire = ReadOptionalString(root, "audio_profile");
            string? audioRoleWire = ReadOptionalString(root, "audio_role");
            string? activeAecModeWire = ReadOptionalString(root, "active_aec_mode");
            double loopbackGain = root.TryGetProperty("loopback_gain", out JsonElement lbGainEl)
                && lbGainEl.TryGetDouble(out double parsedGain)
                ? LoopbackDefaults.ClampGain(parsedGain)
                : LoopbackDefaults.DefaultGain;
            bool loopbackUplinkPaused = ReadOptionalBool(root, "loopback_uplink_paused");
            string? localIdentity = !string.IsNullOrWhiteSpace(snapshotIdentity)
                ? snapshotIdentity
                : fallbackLocalIdentity;

            var participantsByIdentity = new Dictionary<string, ParticipantState>(StringComparer.Ordinal);
            if (root.TryGetProperty("participants", out JsonElement participantsElement)
                && participantsElement.ValueKind != JsonValueKind.Null)
            {
                if (participantsElement.ValueKind != JsonValueKind.Array)
                {
                    return false;
                }

                foreach (JsonElement item in participantsElement.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object)
                    {
                        continue;
                    }

                    string? identity = ReadOptionalString(item, "identity");
                    if (string.IsNullOrWhiteSpace(identity)
                        || AudioMixConstants.IsMixerIdentity(identity, mixerIdentity))
                    {
                        continue;
                    }

                    string? rawDisplayName = ReadOptionalString(item, "display_name");
                    string displayName = string.IsNullOrWhiteSpace(rawDisplayName) ? identity : rawDisplayName;
                    bool isMuted = ReadOptionalBool(item, "is_muted");
                    bool isDeafened = ReadOptionalBool(item, "is_deafened");
                    bool isLocal = !string.IsNullOrWhiteSpace(localIdentity)
                        && string.Equals(identity, localIdentity, StringComparison.Ordinal);
                    float audioLevel = ReadOptionalFloat(item, "audio_level");
                    bool rawIsSpeaking = ReadOptionalBool(item, "is_speaking");
                    bool isSpeaking;
                    if (isLocal)
                    {
                        isSpeaking = LocalSpeakingResolver.Resolve(
                            connectionState: connectionState,
                            isMuted: muted || isMuted,
                            isDeafened: deafened || isDeafened,
                            isLoopbackActive: loopbackMode != LoopbackMode.Off,
                            isTransmitting: transmitting,
                            isPostVadGateOpen: rawIsSpeaking,
                            isLoopbackUplinkPaused: loopbackUplinkPaused,
                            transmitMode: transmitMode,
                            isPttActive: pttActive);
                        if (muted || deafened || isMuted || isDeafened || (!transmitting && !rawIsSpeaking))
                        {
                            audioLevel = 0f;
                        }
                    }
                    else
                    {
                        isSpeaking = rawIsSpeaking;
                    }

                    participantsByIdentity[identity] = new ParticipantState(
                        Identity: identity,
                        DisplayName: displayName,
                        IsSpeaking: isSpeaking,
                        IsMuted: isMuted,
                        IsDeafened: isDeafened,
                        IsLocal: isLocal,
                        AudioLevel: audioLevel);
                }
            }

            ParticipantState[] sorted = participantsByIdentity.Values
                .OrderBy(p => p.DisplayName, StringComparer.OrdinalIgnoreCase)
                .ThenBy(p => p.Identity, StringComparer.Ordinal)
                .ToArray();

            float rawLoopbackLevel = ReadOptionalFloat(root, "loopback_audio_level");
            float loopbackAudioLevel = loopbackMode == LoopbackMode.Off || deafened ? 0f : rawLoopbackLevel;
            LoopbackTelemetry? loopbackTelemetry = null;
            if (root.TryGetProperty("loopback_telemetry", out JsonElement lbTelEl)
                && lbTelEl.ValueKind == JsonValueKind.Object)
            {
                loopbackTelemetry = new LoopbackTelemetry(
                    RttMs: lbTelEl.TryGetProperty("rtt_ms", out JsonElement rttEl) && rttEl.TryGetUInt32(out uint rtt) ? rtt : null,
                    JitterMs: lbTelEl.TryGetProperty("jitter_ms", out JsonElement jitEl) && jitEl.TryGetSingle(out float jit) ? jit : null,
                    PacketLossPct: lbTelEl.TryGetProperty("packet_loss_pct", out JsonElement lossEl) && lossEl.TryGetSingle(out float loss) ? loss : null,
                    BitrateKbps: lbTelEl.TryGetProperty("bitrate_kbps", out JsonElement brEl) && brEl.TryGetUInt32(out uint br) ? br : null,
                    AudioCodec: ReadOptionalString(lbTelEl, "audio_codec"),
                    AudioProfile: ReadOptionalString(lbTelEl, "audio_profile"));
            }

            snapshot = new NativeVoiceStateSnapshot(
                ConnectionState: connectionState,
                RoomName: roomName,
                ChannelId: channelId,
                Identity: snapshotIdentity,
                Muted: muted,
                Deafened: deafened,
                Transmitting: transmitting,
                Participants: sorted,
                LocalAudioLevel: localAudioLevel,
                LoopbackMode: loopbackMode,
                LoopbackGain: loopbackGain,
                LoopbackUplinkPaused: loopbackUplinkPaused,
                LoopbackAudioLevel: loopbackAudioLevel,
                LoopbackTelemetry: loopbackTelemetry,
                PttActive: pttActive,
                LocalMicPreviewActive: localMicPreviewActive,
                LocalMicPreviewLevel: localMicPreviewLevel,
                AudioProfileWire: audioProfileWire,
                LocalInputMonitorLevel: localInputMonitorLevel,
                LocalInputMonitorDbfs: localInputMonitorDbfs,
                AudioRoleWire: audioRoleWire,
                ActiveAecModeWire: activeAecModeWire);
            return true;
        }
    }

    public void Dispose()
    {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    private void Dispose(bool disposing)
    {
        nint handleToDestroy;
        CancellationTokenSource? pollCts = null;
        Task? pollTask = null;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            handleToDestroy = _handle;
            _handle = nint.Zero;
            if (disposing)
            {
                (pollCts, pollTask) = DetachPollingLocked();
                _activeSwitchGeneration = 0;
                _switchStatus = ChannelSwitchStatus.Idle;
                _connectionState = VoiceConnectionState.Disconnected;
                _activeChannelId = null;
                _activeRoomName = null;
                _activeServerUrl = null;
                _activeStreamServerUrl = null;
                _streamRoomStatus = StreamRoomStatusSnapshot.Disconnected;
                _localIdentity = null;
                _isTransmitting = false;
                _isPttActive = false;
                _isPostVadGateOpen = false;
                _localMicPreviewActive = false;
                _localMicPreviewLevel = 0f;
                _localAudioLevel = 0f;
                _activeAecMode = ActiveAecMode.None;
                ResetAudioMixTrackingLocked();
                _lastSnapshotJson = null;
                _nativeParticipants = [];
            }
        }

        if (disposing)
        {
            CancelAndDisposeWhenDone(pollCts, pollTask);
            if (_fallback is not null)
            {
                _fallback.StateChanged -= OnFallbackStateChanged;
                _fallback.SwitchStatusChanged -= OnFallbackSwitchStatusChanged;
                _fallback.AudioMixActionsAvailable -= OnFallbackAudioMixActionsAvailable;
                if (_fallback is IDisposable disposableFallback)
                {
                    disposableFallback.Dispose();
                }
            }
        }

        if (handleToDestroy != nint.Zero)
        {
            if (disposing && _streamRoomSupported)
            {
                try
                {
                    _ = _disconnectStreamRoomNative(handleToDestroy);
                }
                catch (EntryPointNotFoundException)
                {
                    // Ignore missing optional export during teardown.
                }
                catch (DllNotFoundException)
                {
                    // Ignore missing native library during teardown.
                }
            }

            _destroyNative(handleToDestroy);
        }
    }

    private string? ReadNativeStateJsonLocked()
    {
        if (_stateJsonProvider is not null)
        {
            return _stateJsonProvider();
        }

        return _handle == nint.Zero ? null : MumboVoiceNative.GetStateJson(_handle);
    }

    private void TrySyncFromNativeStateLocked(
        bool allowDisconnect,
        out bool changed,
        out bool shouldStopPolling)
    {
        changed = false;
        shouldStopPolling = false;

        string? json = ReadNativeStateJsonLocked();
        if (string.IsNullOrWhiteSpace(json))
        {
            return;
        }

        // Fast path: skip JSON parsing, sorting, and UI notifications when native state is unchanged.
        if (string.Equals(json, _lastSnapshotJson, StringComparison.Ordinal))
        {
            return;
        }

        if (!TryParseStateSnapshot(json, _localIdentity, out NativeVoiceStateSnapshot? snapshot, _transmitMode, _configuredMixerIdentity)
            || snapshot is null)
        {
            return;
        }

        _lastSnapshotJson = json;

        if (snapshot.ConnectionState == VoiceConnectionState.Disconnected)
        {
            if (!allowDisconnect)
            {
                return;
            }

            AudioRole nextDisconnectedRole = !_hasLocalAudioRoleOverride && !string.IsNullOrWhiteSpace(snapshot.AudioRoleWire)
                ? AudioRoleDefaults.ParseAudioRole(snapshot.AudioRoleWire)
                : _audioRole;
            ActiveAecMode nextDisconnectedAec = !string.IsNullOrWhiteSpace(snapshot.ActiveAecModeWire)
                ? AudioRoleDefaults.ParseActiveAecMode(snapshot.ActiveAecModeWire)
                : ActiveAecMode.None;
            AudioRoleStatus prevDisconnectedRoleStatus = _audioRoleStatus;

            changed = _connectionState != VoiceConnectionState.Disconnected
                || _activeChannelId is not null
                || _activeRoomName is not null
                || _localIdentity is not null
                || _isTransmitting
                || _localAudioLevel != 0f
                || _nativeParticipants.Count > 0
                || _audioRole != nextDisconnectedRole
                || _activeAecMode != nextDisconnectedAec;
            _connectionState = VoiceConnectionState.Disconnected;
            _activeChannelId = null;
            _activeRoomName = null;
            _activeServerUrl = null;
            _activeStreamServerUrl = null;
            _streamRoomStatus = StreamRoomStatusSnapshot.Disconnected;
            _localIdentity = null;
            _isTransmitting = false;
            _isPttActive = false;
            _isPostVadGateOpen = false;
            _localAudioLevel = 0f;
            _localInputMonitorLevel = 0f;
            _localInputMonitorDbfs = MumboVoiceNative.MinMonitorDbfs;
            _localMicPreviewActive = snapshot.LocalMicPreviewActive;
            _localMicPreviewLevel = snapshot.LocalMicPreviewLevel;
            _audioRole = nextDisconnectedRole;
            _activeAecMode = nextDisconnectedAec;
            if (!TryRefreshAudioRoleStatusLocked())
            {
                _audioRoleStatus = BuildFallbackAudioRoleStatusLocked() with
                {
                    ActiveAecMode = nextDisconnectedAec,
                };
            }
            if (_audioRoleStatus != prevDisconnectedRoleStatus)
            {
                changed = true;
            }
            _nativeParticipants = [];
            shouldStopPolling = true;
            return;
        }

        string? nextChannelId = !string.IsNullOrWhiteSpace(snapshot.ChannelId)
            ? snapshot.ChannelId
            : _activeChannelId;
        string? nextRoomName = !string.IsNullOrWhiteSpace(snapshot.RoomName)
            ? snapshot.RoomName
            : _activeRoomName;
        string? nextIdentity = !string.IsNullOrWhiteSpace(snapshot.Identity)
            ? snapshot.Identity
            : _localIdentity;
        bool nextPostVadGateOpen = snapshot.Participants.FirstOrDefault(p => p.IsLocal)?.IsSpeaking ?? false;
        AudioQualityProfile nextAudioQualityProfile = _audioQualityProfile;
        // A room's native snapshot must not become the default for a later, policy-free join.
        if (!_hasLocalAudioQualityOverride && !_hasRoomAudioPolicy && !string.IsNullOrWhiteSpace(snapshot.AudioProfileWire))
        {
            string currentEngineWire = AudioQualityDefaults.ToVoiceEngineProfileWireName(
                _audioQualityProfile,
                _hiResAudioEnabled);
            if (!string.Equals(currentEngineWire, snapshot.AudioProfileWire.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                nextAudioQualityProfile = AudioQualityDefaults.ParseProfile(snapshot.AudioProfileWire);
            }
        }

        AudioRole nextAudioRole = !_hasLocalAudioRoleOverride && !string.IsNullOrWhiteSpace(snapshot.AudioRoleWire)
            ? AudioRoleDefaults.ParseAudioRole(snapshot.AudioRoleWire)
            : _audioRole;
        ActiveAecMode nextActiveAecMode = !string.IsNullOrWhiteSpace(snapshot.ActiveAecModeWire)
            ? AudioRoleDefaults.ParseActiveAecMode(snapshot.ActiveAecModeWire)
            : _activeAecMode;
        AudioRoleStatus prevRoleStatus = _audioRoleStatus;

        if (_connectionState != snapshot.ConnectionState
            || !string.Equals(_activeChannelId, nextChannelId, StringComparison.Ordinal)
            || !string.Equals(_activeRoomName, nextRoomName, StringComparison.Ordinal)
            || !string.Equals(_localIdentity, nextIdentity, StringComparison.Ordinal)
            || _isMuted != snapshot.Muted
            || _isDeafened != snapshot.Deafened
            || _isTransmitting != snapshot.Transmitting
            || _isPttActive != snapshot.PttActive
            || _isPostVadGateOpen != nextPostVadGateOpen
            || _audioQualityProfile != nextAudioQualityProfile
            || _audioRole != nextAudioRole
            || _activeAecMode != nextActiveAecMode
            || _localMicPreviewActive != snapshot.LocalMicPreviewActive
            || !AudioLevelsEqual(_localMicPreviewLevel, snapshot.LocalMicPreviewLevel)
            || !AudioLevelsEqual(_localAudioLevel, snapshot.LocalAudioLevel)
            || !AudioLevelsEqual(_localInputMonitorLevel, snapshot.LocalInputMonitorLevel)
            || Math.Abs(_localInputMonitorDbfs - snapshot.LocalInputMonitorDbfs) > 0.05f
            || _loopbackMode != snapshot.LoopbackMode
            || Math.Abs(_loopbackGain - snapshot.LoopbackGain) > 0.001
            || _loopbackUplinkPaused != snapshot.LoopbackUplinkPaused
            || !AudioLevelsEqual(_loopbackAudioLevel, snapshot.LoopbackAudioLevel)
            || _loopbackTelemetry != snapshot.LoopbackTelemetry
            || !ParticipantsEqual(_nativeParticipants, snapshot.Participants))
        {
            _connectionState = snapshot.ConnectionState;
            _activeChannelId = nextChannelId;
            _activeRoomName = nextRoomName;
            _localIdentity = nextIdentity;
            _isMuted = snapshot.Muted;
            _isDeafened = snapshot.Deafened;
            _isTransmitting = snapshot.Transmitting;
            _isPttActive = snapshot.PttActive;
            _isPostVadGateOpen = nextPostVadGateOpen;
            _audioQualityProfile = nextAudioQualityProfile;
            _audioRole = nextAudioRole;
            _activeAecMode = nextActiveAecMode;
            _localMicPreviewActive = snapshot.LocalMicPreviewActive;
            _localMicPreviewLevel = snapshot.LocalMicPreviewLevel;
            _localAudioLevel = snapshot.LocalAudioLevel;
            _localInputMonitorLevel = snapshot.LocalInputMonitorLevel;
            _localInputMonitorDbfs = snapshot.LocalInputMonitorDbfs;
            _loopbackMode = snapshot.LoopbackMode;
            _loopbackGain = snapshot.LoopbackGain;
            _loopbackUplinkPaused = snapshot.LoopbackUplinkPaused;
            _loopbackAudioLevel = snapshot.LoopbackAudioLevel;
            _loopbackTelemetry = snapshot.LoopbackTelemetry;
            _nativeParticipants = snapshot.Participants;
            changed = true;
        }

        if (!TryRefreshAudioRoleStatusLocked())
        {
            _audioRoleStatus = BuildFallbackAudioRoleStatusLocked() with
            {
                ActiveAecMode = !string.IsNullOrWhiteSpace(snapshot.ActiveAecModeWire)
                    ? nextActiveAecMode
                    : BuildFallbackAudioRoleStatusLocked().ActiveAecMode,
            };
        }

        if (_audioRoleStatus != prevRoleStatus)
        {
            changed = true;
        }
    }

    private (CancellationTokenSource? PreviousCts, Task? PreviousTask) StartPollingLocked()
    {
        (CancellationTokenSource? previousCts, Task? previousTask) = DetachPollingLocked();
        var cts = new CancellationTokenSource();
        CancellationToken token = cts.Token;
        _pollCts = cts;
        _pollTask = Task.Run(() => PollLoopAsync(token), CancellationToken.None);
        return (previousCts, previousTask);
    }

    private (CancellationTokenSource? Cts, Task? Task) DetachPollingLocked()
    {
        CancellationTokenSource? cts = _pollCts;
        Task? task = _pollTask;
        _pollCts = null;
        _pollTask = null;
        return (cts, task);
    }

    private async Task PollLoopAsync(CancellationToken cancellationToken)
    {
        try
        {
            using var timer = new PeriodicTimer(_pollInterval);
            while (await timer.WaitForNextTickAsync(cancellationToken).ConfigureAwait(false))
            {
                if (cancellationToken.IsCancellationRequested)
                {
                    break;
                }

                bool changed;
                bool remoteDisconnected;
                try
                {
                    changed = SyncFromNativeState(cancellationToken, out remoteDisconnected);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    break;
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
                catch
                {
                    // Guard against transient native/parse errors so polling never dies silently.
                    continue;
                }

                if (changed
                    && (remoteDisconnected || !cancellationToken.IsCancellationRequested)
                    && !IsDisposed())
                {
                    bool previous = InPollCallback.Value;
                    InPollCallback.Value = true;
                    try
                    {
                        RaiseStateChanged();
                    }
                    catch
                    {
                        // Guard against subscriber exceptions so one bad listener cannot kill polling.
                    }
                    finally
                    {
                        InPollCallback.Value = previous;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // Expected on disconnect or Dispose.
        }
        catch (ObjectDisposedException)
        {
            // Expected if disposed concurrently.
        }
    }

    private bool IsDisposed()
    {
        lock (_sync)
        {
            return _disposed;
        }
    }

    private static async Task StopPollingAsync(CancellationTokenSource? cts, Task? task)
    {
        if (cts is null && task is null)
        {
            return;
        }

        TryCancel(cts);
        if (task is not null && !InPollCallback.Value)
        {
            try
            {
                await task.ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
            }
            catch (ObjectDisposedException)
            {
            }
        }

        if (task is null || task.IsCompleted)
        {
            cts?.Dispose();
        }
        else if (cts is not null)
        {
            _ = task.ContinueWith(
                static (_, state) => ((CancellationTokenSource)state!).Dispose(),
                cts,
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }

    private static void CancelAndDisposeWhenDone(CancellationTokenSource? cts, Task? task)
    {
        if (cts is null && task is null)
        {
            return;
        }

        TryCancel(cts);
        if (task is null || task.IsCompleted)
        {
            cts?.Dispose();
            return;
        }

        if (cts is not null)
        {
            _ = task.ContinueWith(
                static (_, state) => ((CancellationTokenSource)state!).Dispose(),
                cts,
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }

    private static void TryCancel(CancellationTokenSource? cts)
    {
        if (cts is null)
        {
            return;
        }

        try
        {
            cts.Cancel();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private static bool TryParseConnectionState(JsonElement element, out VoiceConnectionState state)
    {
        if (element.ValueKind == JsonValueKind.String)
        {
            string? value = element.GetString();
            if (string.Equals(value, "Disconnected", StringComparison.OrdinalIgnoreCase))
            {
                state = VoiceConnectionState.Disconnected;
                return true;
            }

            if (string.Equals(value, "Connecting", StringComparison.OrdinalIgnoreCase))
            {
                state = VoiceConnectionState.Connecting;
                return true;
            }

            if (string.Equals(value, "Connected", StringComparison.OrdinalIgnoreCase))
            {
                state = VoiceConnectionState.Connected;
                return true;
            }
        }
        else if (element.ValueKind == JsonValueKind.Object)
        {
            if (element.TryGetProperty("Reconnecting", out _))
            {
                state = VoiceConnectionState.Reconnecting;
                return true;
            }

            if (element.TryGetProperty("Failed", out _))
            {
                state = VoiceConnectionState.Disconnected;
                return true;
            }
        }

        state = VoiceConnectionState.Disconnected;
        return false;
    }

    private static string? ReadOptionalString(JsonElement obj, string propertyName) =>
        obj.TryGetProperty(propertyName, out JsonElement element) && element.ValueKind == JsonValueKind.String
            ? element.GetString()
            : null;

    private static bool ReadOptionalBool(JsonElement obj, string propertyName) =>
        obj.TryGetProperty(propertyName, out JsonElement element) && element.ValueKind == JsonValueKind.True;

    private static float ReadOptionalFloat(JsonElement obj, string propertyName)
    {
        if (!obj.TryGetProperty(propertyName, out JsonElement element)
            || element.ValueKind != JsonValueKind.Number
            || !element.TryGetSingle(out float value))
        {
            return 0f;
        }

        return SanitizeAudioLevel(value);
    }

    private static float SanitizeAudioLevel(float value) =>
        float.IsFinite(value) ? Math.Clamp(value, 0f, 1f) : 0f;

    private static bool AudioLevelsEqual(float left, float right)
    {
        if (left == 0f || right == 0f)
        {
            return left == right;
        }

        return MathF.Abs(left - right) <= AudioLevelEpsilon;
    }

    private static bool ParticipantsEqual(
        IReadOnlyList<ParticipantState> left,
        IReadOnlyList<ParticipantState> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        for (int i = 0; i < left.Count; i++)
        {
            ParticipantState a = left[i];
            ParticipantState b = right[i];
            if (!string.Equals(a.Identity, b.Identity, StringComparison.Ordinal)
                || !string.Equals(a.DisplayName, b.DisplayName, StringComparison.Ordinal)
                || a.IsSpeaking != b.IsSpeaking
                || a.IsMuted != b.IsMuted
                || a.IsDeafened != b.IsDeafened
                || a.IsLocal != b.IsLocal
                || !AudioLevelsEqual(a.AudioLevel, b.AudioLevel))
            {
                return false;
            }
        }

        return true;
    }

    private void UpdateLocalParticipantLocked()
    {
        bool canSpeak = LocalSpeakingResolver.Resolve(
            connectionState: _connectionState,
            isMuted: _isMuted,
            isDeafened: _isDeafened,
            isLoopbackActive: _loopbackMode != LoopbackMode.Off,
            isTransmitting: _isTransmitting,
            isPostVadGateOpen: _isPostVadGateOpen,
            isLoopbackUplinkPaused: _loopbackUplinkPaused,
            transmitMode: _transmitMode,
            isPttActive: _isPttActive);
        var updated = new ParticipantState[_nativeParticipants.Count];
        for (int i = 0; i < _nativeParticipants.Count; i++)
        {
            ParticipantState current = _nativeParticipants[i];
            updated[i] = current.IsLocal
                ? current with
                {
                    IsMuted = _isMuted,
                    IsDeafened = _isDeafened,
                    IsSpeaking = canSpeak,
                    AudioLevel = canSpeak ? current.AudioLevel : 0f,
                }
                : current;
        }

        _nativeParticipants = updated;
    }

    private void OnFallbackStateChanged(object? sender, EventArgs e) => RaiseStateChanged();

    private void OnFallbackSwitchStatusChanged(object? sender, ChannelSwitchStatus status) =>
        RaiseSwitchStatusChanged(status);

    private void OnFallbackAudioMixActionsAvailable(object? sender, IReadOnlyList<AudioMixNativeAction> actions) =>
        RaiseAudioMixActionsAvailable(actions);

    private ChannelSwitchStatus? ReadSwitchStatusLocked()
    {
        if (!_warmSwitchSupported || _handle == nint.Zero)
        {
            return null;
        }

        try
        {
            string? json = _switchStatusJsonNative(_handle);
            return ChannelSwitchStatus.TryParseJson(json, out ChannelSwitchStatus? parsed) ? parsed : null;
        }
        catch (EntryPointNotFoundException)
        {
            _warmSwitchSupported = false;
            return null;
        }
    }

    private string? ExtractNativeLastErrorLocked()
    {
        string? json = ReadNativeStateJsonLocked();
        if (string.IsNullOrWhiteSpace(json))
        {
            return null;
        }

        try
        {
            using JsonDocument doc = JsonDocument.Parse(json);
            if (doc.RootElement.TryGetProperty("last_error", out JsonElement err)
                && err.ValueKind == JsonValueKind.String)
            {
                return err.GetString();
            }
        }
        catch (JsonException)
        {
            // Ignore malformed snapshot JSON when formatting error details.
        }

        return null;
    }

    internal string BuildConnectPayloadJson(JoinTokenResponse token)
    {
        static bool IsKnownProfile(string? profile) => profile is "voice" or "low_bandwidth" or "music_hifi";

        // Pass the room policy and user target separately. Rust applies the ceiling
        // on first publish and again when preferences or network conditions change.
        AudioProfilePreset? preset = token.AudioPreset is { MaxBitrateBps: > 0 } candidate
            && IsKnownProfile(candidate.Profile)
            && (token.AudioProfile != "low_bandwidth" || candidate.Profile == "low_bandwidth")
            ? candidate : null;
        string? roomProfile = preset?.Profile ?? (IsKnownProfile(token.AudioProfile) ? token.AudioProfile : null);
        uint effectiveBitrate = _audioBitrateBps == 0
            ? AudioQualityDefaults.DefaultBitrateBps
            : AudioQualityDefaults.ClampBitrateBps(_audioBitrateBps);
        bool muted = _isMuted || _isDeafened;
        Dictionary<string, SpeakerMixPreference>? sanitizedSpeakers = null;
        if (_initialAudioMixSpeakers is { Count: > 0 } initial)
        {
            var valid = new List<KeyValuePair<string, SpeakerMixPreference>>(initial.Count);
            foreach ((string id, SpeakerMixPreference pref) in initial)
            {
                if (AudioMixConstants.IsValidSpeakerIdentity(id, token.AudioMix?.ResolvedMixerIdentity)
                    && !string.Equals(id, token.Identity, StringComparison.Ordinal))
                {
                    valid.Add(new KeyValuePair<string, SpeakerMixPreference>(id, pref.Clamped()));
                }
            }

            if (valid.Count > 0)
            {
                IEnumerable<KeyValuePair<string, SpeakerMixPreference>> capped =
                    valid.Count <= AudioMixConstants.MaxSpeakerPreferences
                        ? valid
                        : valid
                            .OrderByDescending(kv => kv.Value.Split)
                            .ThenBy(kv => kv.Key, StringComparer.Ordinal)
                            .Take(AudioMixConstants.MaxSpeakerPreferences);
                sanitizedSpeakers = new Dictionary<string, SpeakerMixPreference>(
                    Math.Min(valid.Count, AudioMixConstants.MaxSpeakerPreferences),
                    StringComparer.Ordinal);
                foreach (KeyValuePair<string, SpeakerMixPreference> kv in capped)
                {
                    sanitizedSpeakers[kv.Key] = kv.Value;
                }
            }
        }

        var payload = new
        {
            url = token.Url,
            token = token.Token,
            channel_id = token.ChannelId,
            room_name = token.RoomName,
            identity = token.Identity,
            display_name = token.DisplayName,
            voice_node_id = token.VoiceNodeId,
            voice_node_region = token.VoiceNodeRegion,
            stream_node_id = token.StreamNodeId,
            stream_node_region = token.StreamNodeRegion,
            stream_split = token.StreamSplit,
            live_room_name = token.LiveRoomName,
            audio_mix = token.AudioMix is { } mix ? new
            {
                mode = mix.ParsedMode.ToWireName(),
                reason = string.IsNullOrWhiteSpace(mix.Reason) ? mix.ParsedReason.ToWireName() : mix.Reason,
                mixer_identity = mix.ResolvedMixerIdentity,
                mix_track_name = mix.ResolveMixTrackName(token.Identity),
                sample_rate_hz = mix.SampleRateHz > 0 ? mix.SampleRateHz : AudioMixConstants.DefaultSampleRateHz,
                channels = mix.Channels > 0 ? mix.Channels : AudioMixConstants.DefaultChannels,
            } : null,
            audio_mix_speakers = sanitizedSpeakers ?? new Dictionary<string, SpeakerMixPreference>(StringComparer.Ordinal),
            options = new
            {
                muted,
                deafened = _isDeafened,
                echo_cancellation = true,
                noise_suppression = true,
                auto_gain_control = _autoGainControlEnabled,
                e2ee_enabled = token.E2eeEnabled,
                e2ee_mode = string.IsNullOrWhiteSpace(token.E2eeMode) ? "none" : token.E2eeMode,
                audio_profile = roomProfile ?? AudioQualityDefaults.ToVoiceEngineProfileWireName(
                    _audioQualityProfile,
                    _hiResAudioEnabled),
                audio_preset = preset,
                allow_screen_share = token.AllowScreenShare,
                allow_video = token.AllowVideo,
                auto_reconnect = true,
                force_relay = false,
                target_bitrate_bps = effectiveBitrate,
                hi_res_audio = _hiResAudioEnabled,
                audio_role = AudioRoleDefaults.ToWireName(_audioRole),
            },
        };
        return JsonSerializer.Serialize(payload);
    }

    public LiveTracksSnapshot? GetLiveTracksSnapshot()
    {
        if (_fallback is not null)
        {
            return _fallback.GetLiveTracksSnapshot();
        }

        lock (_sync)
        {
            if (_disposed || !_liveStageSupported || _handle == nint.Zero)
            {
                return LiveTracksSnapshot.Empty;
            }

            try
            {
                string? json = _liveTracksJsonNative(_handle);
                return LiveTracksSnapshot.TryParseJson(json, out LiveTracksSnapshot? parsed) && parsed is not null
                    ? parsed
                    : LiveTracksSnapshot.Empty;
            }
            catch (EntryPointNotFoundException)
            {
                _liveStageSupported = false;
                return LiveTracksSnapshot.Empty;
            }
            catch (DllNotFoundException)
            {
                _liveStageSupported = false;
                return LiveTracksSnapshot.Empty;
            }
        }
    }

    public async Task<int> SetVideoTrackSubscribedAsync(
        string trackSid,
        bool subscribed,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_fallback is not null)
        {
            return await _fallback.SetVideoTrackSubscribedAsync(trackSid, subscribed, cancellationToken)
                .ConfigureAwait(false);
        }

        if (string.IsNullOrWhiteSpace(trackSid))
        {
            return MumboVoiceNative.ErrInvalidArg;
        }

        return await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || !_liveStageSupported || _handle == nint.Zero)
                {
                    return MumboVoiceNative.ErrTransport;
                }

                try
                {
                    return _setVideoTrackSubscribedNative(_handle, trackSid.Trim(), subscribed);
                }
                catch (EntryPointNotFoundException)
                {
                    _liveStageSupported = false;
                    return MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    _liveStageSupported = false;
                    return MumboVoiceNative.ErrTransport;
                }
            }
        }, cancellationToken).ConfigureAwait(false);
    }

    public VideoFramePollStatus TryPollVideoFrameRgba(
        string trackSid,
        Span<byte> destination,
        out VideoFrameMetadata metadata)
    {
        metadata = default;
        if (_fallback is not null)
        {
            return _fallback.TryPollVideoFrameRgba(trackSid, destination, out metadata);
        }

        if (string.IsNullOrWhiteSpace(trackSid))
        {
            return VideoFramePollStatus.Error;
        }

        lock (_sync)
        {
            if (_disposed || !_liveStageSupported || _handle == nint.Zero)
            {
                return VideoFramePollStatus.NoFrame;
            }

            try
            {
                int status = _pollVideoFrameRgbaNative(
                    _handle,
                    trackSid.Trim(),
                    destination,
                    out uint width,
                    out uint height,
                    out uint stride,
                    out long timestampUs);
                metadata = new VideoFrameMetadata(width, height, stride, timestampUs);
                return status switch
                {
                    MumboVoiceNative.StatusOk => VideoFramePollStatus.Ok,
                    MumboVoiceNative.StatusNoFrame => VideoFramePollStatus.NoFrame,
                    MumboVoiceNative.ErrBufferTooSmall => VideoFramePollStatus.BufferTooSmall,
                    _ => VideoFramePollStatus.Error,
                };
            }
            catch (EntryPointNotFoundException)
            {
                _liveStageSupported = false;
                return VideoFramePollStatus.NoFrame;
            }
            catch (DllNotFoundException)
            {
                _liveStageSupported = false;
                return VideoFramePollStatus.NoFrame;
            }
        }
    }

    public async Task<int> SetScreenAudioVolumeAsync(
        string? trackSid,
        float volume,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_fallback is not null)
        {
            return await _fallback.SetScreenAudioVolumeAsync(trackSid, volume, cancellationToken)
                .ConfigureAwait(false);
        }

        float clamped = LiveStageConstants.ClampScreenAudioVolume(volume);
        string? normalizedSid = string.IsNullOrWhiteSpace(trackSid) ? null : trackSid.Trim();
        return await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || !_liveStageSupported || _handle == nint.Zero)
                {
                    return MumboVoiceNative.ErrTransport;
                }

                try
                {
                    return _setScreenAudioVolumeNative(_handle, normalizedSid, clamped);
                }
                catch (EntryPointNotFoundException)
                {
                    _liveStageSupported = false;
                    return MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    _liveStageSupported = false;
                    return MumboVoiceNative.ErrTransport;
                }
            }
        }, cancellationToken).ConfigureAwait(false);
    }

    public async Task<int> SetScreenShareEnabledAsync(
        bool enabled,
        ScreenSharePresetOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_fallback is not null)
        {
            return await _fallback.SetScreenShareEnabledAsync(enabled, options, cancellationToken)
                .ConfigureAwait(false);
        }

        string? presetJson = options is null ? null : JsonSerializer.Serialize(options);
        return await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || !_liveStageSupported || _handle == nint.Zero)
                {
                    return MumboVoiceNative.ErrTransport;
                }

                try
                {
                    return _setScreenShareEnabledNative(_handle, enabled, presetJson);
                }
                catch (EntryPointNotFoundException)
                {
                    _liveStageSupported = false;
                    return MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    _liveStageSupported = false;
                    return MumboVoiceNative.ErrTransport;
                }
            }
        }, cancellationToken).ConfigureAwait(false);
    }

    public async Task<int> ConnectStreamRoomAsync(
        StreamRoomJoinParams joinParams,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(joinParams);
        cancellationToken.ThrowIfCancellationRequested();
        if (_fallback is not null)
        {
            return await _fallback.ConnectStreamRoomAsync(joinParams, cancellationToken)
                .ConfigureAwait(false);
        }

        string trimmedUrl = (joinParams.Url ?? string.Empty).Trim();
        bool validScheme = trimmedUrl.StartsWith("ws://", StringComparison.OrdinalIgnoreCase)
            || trimmedUrl.StartsWith("wss://", StringComparison.OrdinalIgnoreCase);
        if (!validScheme || string.IsNullOrWhiteSpace(joinParams.RoomName) || string.IsNullOrWhiteSpace(joinParams.Token))
        {
            bool changed = false;
            lock (_sync)
            {
                // Never clobber an active Connected secondary stream room on invalid rejoin parameters.
                if (!_streamRoomStatus.IsConnected)
                {
                    _activeStreamServerUrl = null;
                    _streamRoomStatus = new StreamRoomStatusSnapshot(
                        Phase: StreamRoomConnectionPhase.Failed,
                        StreamSplit: true,
                        StreamNodeId: joinParams.StreamNodeId,
                        StreamNodeRegion: joinParams.StreamNodeRegion,
                        RoomName: joinParams.RoomName,
                        LastError: "Invalid stream room endpoint or token.");
                    changed = true;
                }
            }

            if (changed)
            {
                RaiseStateChanged();
            }

            return MumboVoiceNative.ErrInvalidArg;
        }

        string payloadJson = JsonSerializer.Serialize(joinParams);
        int code = MumboVoiceNative.ErrTransport;
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (_disposed || !_streamRoomSupported || _handle == nint.Zero)
                {
                    _activeStreamServerUrl = null;
                    _streamRoomStatus = new StreamRoomStatusSnapshot(
                        Phase: StreamRoomConnectionPhase.Failed,
                        StreamSplit: true,
                        StreamNodeId: joinParams.StreamNodeId,
                        StreamNodeRegion: joinParams.StreamNodeRegion,
                        RoomName: joinParams.RoomName,
                        LastError: "Stream room support is unavailable in this native runtime.");
                    code = MumboVoiceNative.ErrTransport;
                    return;
                }

                try
                {
                    // Strictly secondary Live-Stream room: NEVER starts microphone capture or alters primary Voice state.
                    code = _connectStreamRoomNative(_handle, payloadJson);
                }
                catch (EntryPointNotFoundException)
                {
                    _streamRoomSupported = false;
                    code = MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    _streamRoomSupported = false;
                    code = MumboVoiceNative.ErrTransport;
                }

                StreamRoomStatusSnapshot? nativeSnap = ReadStreamRoomStatusLocked();
                if (code == MumboVoiceNative.StatusOk)
                {
                    _activeStreamServerUrl = trimmedUrl;
                    _streamRoomStatus = nativeSnap ?? new StreamRoomStatusSnapshot(
                        Phase: StreamRoomConnectionPhase.Connected,
                        StreamSplit: true,
                        StreamNodeId: joinParams.StreamNodeId,
                        StreamNodeRegion: joinParams.StreamNodeRegion,
                        RoomName: joinParams.RoomName,
                        LastError: null);
                }
                else
                {
                    _activeStreamServerUrl = null;
                    string fallbackErr = ChannelSwitchStatus.SanitizeError(
                        ExtractNativeLastErrorLocked() ?? $"Live-Stream node unavailable (code {code}).");
                    _streamRoomStatus = nativeSnap is { IsFailed: true }
                        ? nativeSnap with
                        {
                            StreamSplit = true,
                            StreamNodeId = nativeSnap.StreamNodeId ?? joinParams.StreamNodeId,
                            StreamNodeRegion = nativeSnap.StreamNodeRegion ?? joinParams.StreamNodeRegion,
                            RoomName = nativeSnap.RoomName ?? joinParams.RoomName,
                            LastError = ChannelSwitchStatus.SanitizeError(nativeSnap.LastError ?? fallbackErr),
                        }
                        : new StreamRoomStatusSnapshot(
                            Phase: StreamRoomConnectionPhase.Failed,
                            StreamSplit: true,
                            StreamNodeId: joinParams.StreamNodeId,
                            StreamNodeRegion: joinParams.StreamNodeRegion,
                            RoomName: joinParams.RoomName,
                            LastError: fallbackErr);
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        RaiseStateChanged();
        return code;
    }

    public async Task<int> DisconnectStreamRoomAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_fallback is not null)
        {
            return await _fallback.DisconnectStreamRoomAsync(cancellationToken)
                .ConfigureAwait(false);
        }

        int code = MumboVoiceNative.StatusOk;
        bool hadState = false;
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                hadState = _activeStreamServerUrl is not null
                    || _streamRoomStatus != StreamRoomStatusSnapshot.Disconnected;
                code = DisconnectStreamRoomLocked();
            }
        }, cancellationToken).ConfigureAwait(false);

        if (hadState)
        {
            RaiseStateChanged();
        }

        return code;
    }

    public StreamRoomStatusSnapshot GetStreamRoomStatus()
    {
        if (_fallback is not null)
        {
            return _fallback.GetStreamRoomStatus();
        }

        lock (_sync)
        {
            if (_disposed || !_streamRoomSupported || _handle == nint.Zero)
            {
                return _streamRoomStatus;
            }

            StreamRoomStatusSnapshot? snap = ReadStreamRoomStatusLocked();
            if (snap is not null)
            {
                _streamRoomStatus = snap;
            }

            return _streamRoomStatus;
        }
    }

    private int DisconnectStreamRoomLocked()
    {
        int code = MumboVoiceNative.StatusOk;
        if (_streamRoomSupported && _handle != nint.Zero)
        {
            try
            {
                code = _disconnectStreamRoomNative(_handle);
            }
            catch (EntryPointNotFoundException)
            {
                _streamRoomSupported = false;
                code = MumboVoiceNative.ErrTransport;
            }
            catch (DllNotFoundException)
            {
                _streamRoomSupported = false;
                code = MumboVoiceNative.ErrTransport;
            }
        }

        _activeStreamServerUrl = null;
        _streamRoomStatus = StreamRoomStatusSnapshot.Disconnected;
        return code;
    }

    private StreamRoomStatusSnapshot? ReadStreamRoomStatusLocked()
    {
        if (!_streamRoomSupported || _handle == nint.Zero)
        {
            return null;
        }

        try
        {
            string? json = _streamRoomStatusJsonNative(_handle);
            return StreamRoomStatusSnapshot.TryParseJson(json, out StreamRoomStatusSnapshot? parsed)
                ? parsed
                : null;
        }
        catch (EntryPointNotFoundException)
        {
            _streamRoomSupported = false;
            return null;
        }
        catch (DllNotFoundException)
        {
            _streamRoomSupported = false;
            return null;
        }
    }

    private bool ShouldTeardownStreamRoomOnSwitchLocked(bool sameServer, JoinTokenResponse nextToken)
    {
        if (!sameServer || !nextToken.StreamSplit)
        {
            return true;
        }

        if (!string.Equals(nextToken.StreamNodeId, _streamRoomStatus.StreamNodeId, StringComparison.Ordinal))
        {
            return true;
        }

        if (!string.Equals(nextToken.LiveRoomName, _streamRoomStatus.RoomName, StringComparison.Ordinal))
        {
            return true;
        }

        return false;
    }

    public E2eeStatusSnapshot E2eeStatus
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.E2eeStatus;
            }

            lock (_sync)
            {
                return _e2eeStatus;
            }
        }
    }

    public async Task<int> SetE2eeKeyAsync(
        ReadOnlyMemory<byte> keyBytes,
        E2eeMode mode,
        E2eeKeyInputMode inputMode,
        int keyIndex = 0,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (mode == E2eeMode.None)
        {
            return await ClearE2eeKeysAsync(cancellationToken).ConfigureAwait(false);
        }

        if (_fallback is not null)
        {
            return await _fallback.SetE2eeKeyAsync(keyBytes, mode, inputMode, keyIndex, cancellationToken)
                .ConfigureAwait(false);
        }

        if (keyBytes.IsEmpty || !E2eeKeyValidator.IsValidKeyIndex(keyIndex))
        {
            lock (_sync)
            {
                _e2eeStatus = new E2eeStatusSnapshot(
                    Enabled: false,
                    State: E2eeStatusState.Error,
                    Mode: mode,
                    Kdf: mode.ToKdfName(),
                    KeyIndex: E2eeKeyValidator.ClampKeyIndex(keyIndex),
                    Epoch: _e2eeStatus.Epoch,
                    ErrorCode: "invalid_arg",
                    Error: E2eeKeyValidator.FormatNativeResultError(MumboVoiceNative.ErrInvalidArg));
            }

            RaiseStateChanged();
            return MumboVoiceNative.ErrInvalidArg;
        }

        int code = await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || _handle == nint.Zero)
                {
                    return MumboVoiceNative.ErrNull;
                }

                try
                {
                    return MumboVoiceNative.SetE2eeKey(
                        _handle,
                        participantId: null,
                        keyIndex,
                        keyBytes.Span,
                        inputMode.ToNativeInputMode());
                }
                catch (EntryPointNotFoundException)
                {
                    return MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    return MumboVoiceNative.ErrTransport;
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        lock (_sync)
        {
            if (code == MumboVoiceNative.StatusOk)
            {
                _e2eeStatus = new E2eeStatusSnapshot(
                    Enabled: true,
                    State: E2eeStatusState.Active,
                    Mode: mode,
                    Kdf: mode.ToKdfName(),
                    KeyIndex: keyIndex,
                    Epoch: 0);
                // Enforce fail-closed Direct (e2ee) on the native audio-mix router immediately.
                if (_audioMixSupported && _handle != nint.Zero && _connectionState == VoiceConnectionState.Connected)
                {
                    var e2eePayload = new AudioMixSessionConfigPayload(
                        Mode: DownlinkAudioMode.Direct.ToWireName(),
                        Reason: AudioMixReason.E2ee.ToWireName(),
                        MixerIdentity: _configuredMixerIdentity,
                        MixTrackName: _configuredMixTrackName,
                        SampleRateHz: AudioMixConstants.DefaultSampleRateHz,
                        Channels: AudioMixConstants.DefaultChannels,
                        E2eeActive: true,
                        HasE2eeKey: true,
                        OwnIdentity: _localIdentity,
                        ServerAudioMixSupported: false);
                    try
                    {
                        _ = _audioMixConfigureNative(_handle, JsonSerializer.Serialize(e2eePayload));
                        _ = TryRefreshAudioMixStatusLocked();
                    }
                    catch (EntryPointNotFoundException)
                    {
                        _audioMixSupported = false;
                    }
                    catch (DllNotFoundException)
                    {
                        _audioMixSupported = false;
                    }
                }
            }
            else
            {
                _e2eeStatus = _e2eeStatus with
                {
                    State = E2eeStatusState.Error,
                    ErrorCode = $"native_{code}",
                    Error = E2eeKeyValidator.FormatNativeResultError(code),
                };
            }
        }

        RaiseStateChanged();
        return code;
    }

    public async Task<int> RotateE2eeKeyAsync(
        ReadOnlyMemory<byte> keyBytes,
        E2eeKeyInputMode inputMode = E2eeKeyInputMode.Passphrase,
        int keyIndex = -1,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return await _fallback.RotateE2eeKeyAsync(keyBytes, inputMode, keyIndex, cancellationToken)
                .ConfigureAwait(false);
        }

        if (keyBytes.IsEmpty)
        {
            return MumboVoiceNative.ErrInvalidArg;
        }

        int code = await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || _handle == nint.Zero)
                {
                    return MumboVoiceNative.ErrNull;
                }

                try
                {
                    return MumboVoiceNative.RotateE2eeKey(
                        _handle,
                        participantId: null,
                        keyIndex,
                        keyBytes.Span,
                        inputMode.ToNativeInputMode());
                }
                catch (EntryPointNotFoundException)
                {
                    return MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    return MumboVoiceNative.ErrTransport;
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        lock (_sync)
        {
            if (code == MumboVoiceNative.StatusOk)
            {
                int nextIndex = keyIndex >= 0
                    ? E2eeKeyValidator.ClampKeyIndex(keyIndex)
                    : ((_e2eeStatus.KeyIndex + 1) % (E2eeKeyValidator.MaxKeyIndex + 1));
                _e2eeStatus = _e2eeStatus with
                {
                    Enabled = true,
                    State = E2eeStatusState.Active,
                    KeyIndex = nextIndex,
                    Epoch = _e2eeStatus.Epoch + 1,
                    ErrorCode = null,
                    Error = null,
                };
            }
            else
            {
                _e2eeStatus = _e2eeStatus with
                {
                    State = E2eeStatusState.Error,
                    ErrorCode = $"native_{code}",
                    Error = E2eeKeyValidator.FormatNativeResultError(code),
                };
            }
        }

        RaiseStateChanged();
        return code;
    }

    public async Task<int> RatchetE2eeKeyAsync(
        int keyIndex = -1,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return await _fallback.RatchetE2eeKeyAsync(keyIndex, cancellationToken).ConfigureAwait(false);
        }

        int code = await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || _handle == nint.Zero)
                {
                    return MumboVoiceNative.ErrNull;
                }

                try
                {
                    return MumboVoiceNative.RatchetE2eeKey(_handle, participantId: null, keyIndex);
                }
                catch (EntryPointNotFoundException)
                {
                    return MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    return MumboVoiceNative.ErrTransport;
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        lock (_sync)
        {
            if (code == MumboVoiceNative.StatusOk)
            {
                int targetIndex = keyIndex >= 0
                    ? E2eeKeyValidator.ClampKeyIndex(keyIndex)
                    : _e2eeStatus.KeyIndex;
                _e2eeStatus = _e2eeStatus with
                {
                    State = E2eeStatusState.Active,
                    KeyIndex = targetIndex,
                    Epoch = _e2eeStatus.Epoch + 1,
                    ErrorCode = null,
                    Error = null,
                };
            }
            else
            {
                _e2eeStatus = _e2eeStatus with
                {
                    State = E2eeStatusState.Error,
                    ErrorCode = $"native_{code}",
                    Error = E2eeKeyValidator.FormatNativeResultError(code),
                };
            }
        }

        RaiseStateChanged();
        return code;
    }

    public async Task<int> ClearE2eeKeysAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return await _fallback.ClearE2eeKeysAsync(cancellationToken).ConfigureAwait(false);
        }

        int code = await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || _handle == nint.Zero)
                {
                    return MumboVoiceNative.StatusOk;
                }

                try
                {
                    return MumboVoiceNative.ClearE2eeKeys(_handle);
                }
                catch (EntryPointNotFoundException)
                {
                    return MumboVoiceNative.StatusOk;
                }
                catch (DllNotFoundException)
                {
                    return MumboVoiceNative.StatusOk;
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        lock (_sync)
        {
            _e2eeStatus = E2eeStatusSnapshot.Disabled;
        }

        RaiseStateChanged();
        return code;
    }

    public event EventHandler<IReadOnlyList<AudioMixNativeAction>>? AudioMixActionsAvailable;

    public AudioMixNativeStatus AudioMixStatus
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.AudioMixStatus;
            }

            lock (_sync)
            {
                return _audioMixStatus;
            }
        }
    }

    public bool SupportsAudioMixRouter
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.SupportsAudioMixRouter;
            }

            lock (_sync)
            {
                return _audioMixSupported && _handle != nint.Zero;
            }
        }
    }

    public bool IsMixTrackSubscribed
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsMixTrackSubscribed;
            }

            lock (_sync)
            {
                return _mixTrackSubscribed;
            }
        }
    }

    public bool IsMixTrackPlayoutMuted
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsMixTrackPlayoutMuted;
            }

            lock (_sync)
            {
                return _isMixTrackPlayoutMuted;
            }
        }
    }

    public IReadOnlySet<string> SubscribedDirectAudioIdentities
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.SubscribedDirectAudioIdentities;
            }

            lock (_sync)
            {
                return new HashSet<string>(_subscribedDirectIdentities, StringComparer.Ordinal);
            }
        }
    }

    public void SetInitialAudioMixSpeakers(IReadOnlyDictionary<string, SpeakerMixPreference>? speakers)
    {
        if (_fallback is not null)
        {
            _fallback.SetInitialAudioMixSpeakers(speakers);
            return;
        }

        lock (_sync)
        {
            if (speakers is null || speakers.Count == 0)
            {
                _initialAudioMixSpeakers = null;
                return;
            }

            var copy = new Dictionary<string, SpeakerMixPreference>(speakers.Count, StringComparer.Ordinal);
            foreach ((string id, SpeakerMixPreference pref) in speakers)
            {
                if (AudioMixConstants.IsValidSpeakerIdentity(id, _configuredMixerIdentity))
                {
                    copy[id] = pref.Clamped();
                }
            }

            _initialAudioMixSpeakers = copy.Count > 0 ? copy : null;
        }
    }

    public async Task<int> ConfigureAudioMixAsync(
        AudioMixSessionConfigPayload config,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(config);
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return await _fallback.ConfigureAudioMixAsync(config, cancellationToken).ConfigureAwait(false);
        }

        string configJson = JsonSerializer.Serialize(config);
        int code = MumboVoiceNative.ErrTransport;
        IReadOnlyList<AudioMixNativeAction> drained = [];
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || !_audioMixSupported || _handle == nint.Zero)
                {
                    code = _handle == nint.Zero ? MumboVoiceNative.ErrNull : MumboVoiceNative.ErrTransport;
                    return;
                }

                if (!string.IsNullOrWhiteSpace(config.MixerIdentity))
                {
                    _configuredMixerIdentity = config.MixerIdentity.Trim();
                }

                if (!string.IsNullOrWhiteSpace(config.MixTrackName))
                {
                    _configuredMixTrackName = config.MixTrackName;
                }

                try
                {
                    code = _audioMixConfigureNative(_handle, configJson);
                }
                catch (EntryPointNotFoundException)
                {
                    _audioMixSupported = false;
                    code = MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    _audioMixSupported = false;
                    code = MumboVoiceNative.ErrTransport;
                }

                if (code == MumboVoiceNative.StatusOk)
                {
                    _ = TryRefreshAudioMixStatusLocked();
                    drained = DrainNativeAudioMixActionsLocked();
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        if (drained.Count > 0)
        {
            RaiseAudioMixActionsAvailable(drained);
        }

        if (code == MumboVoiceNative.StatusOk)
        {
            RaiseStateChanged();
        }

        return code;
    }

    public async Task<int> PushAudioMixEventAsync(
        AudioMixNativeEventPayload audioMixEvent,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(audioMixEvent);
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return await _fallback.PushAudioMixEventAsync(audioMixEvent, cancellationToken).ConfigureAwait(false);
        }

        string eventJson = JsonSerializer.Serialize(audioMixEvent);
        int code = MumboVoiceNative.ErrTransport;
        IReadOnlyList<AudioMixNativeAction> drained = [];
        await Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (_sync)
            {
                if (_disposed || !_audioMixSupported || _handle == nint.Zero)
                {
                    code = _handle == nint.Zero ? MumboVoiceNative.ErrNull : MumboVoiceNative.ErrTransport;
                    return;
                }

                try
                {
                    code = _audioMixEventNative(_handle, eventJson);
                }
                catch (EntryPointNotFoundException)
                {
                    _audioMixSupported = false;
                    code = MumboVoiceNative.ErrTransport;
                }
                catch (DllNotFoundException)
                {
                    _audioMixSupported = false;
                    code = MumboVoiceNative.ErrTransport;
                }

                if (code == MumboVoiceNative.StatusOk)
                {
                    _ = TryRefreshAudioMixStatusLocked();
                    drained = DrainNativeAudioMixActionsLocked();
                }
            }
        }, cancellationToken).ConfigureAwait(false);

        if (drained.Count > 0)
        {
            RaiseAudioMixActionsAvailable(drained);
        }

        if (code == MumboVoiceNative.StatusOk)
        {
            RaiseStateChanged();
        }

        return code;
    }

    public IReadOnlyList<AudioMixNativeAction> PollAudioMixActions()
    {
        if (_fallback is not null)
        {
            return _fallback.PollAudioMixActions();
        }

        lock (_sync)
        {
            if (_disposed || !_audioMixSupported || _handle == nint.Zero)
            {
                return [];
            }

            return DrainNativeAudioMixActionsLocked();
        }
    }

    public AudioMixNativeStatus GetAudioMixStatus()
    {
        if (_fallback is not null)
        {
            return _fallback.GetAudioMixStatus();
        }

        lock (_sync)
        {
            if (_disposed || !_audioMixSupported || _handle == nint.Zero)
            {
                return _audioMixStatus;
            }

            _ = TryRefreshAudioMixStatusLocked();
            return _audioMixStatus;
        }
    }

    public void SetLocalParticipantGain(string identity, float linearGain)
    {
        if (_fallback is not null)
        {
            _fallback.SetLocalParticipantGain(identity, linearGain);
            return;
        }

        if (string.IsNullOrWhiteSpace(identity))
        {
            return;
        }

        lock (_sync)
        {
            if (AudioMixConstants.IsMixerIdentity(identity, _configuredMixerIdentity))
            {
                return;
            }

            // Non-split speakers in Mixed mode MUST NOT modify unsubscribed local tracks.
            if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed
                && !_audioMixStatus.SplitIdentities.Contains(identity, StringComparer.Ordinal)
                && !_subscribedDirectIdentities.Contains(identity))
            {
                return;
            }

            _localParticipantGains[identity] = (float)AudioMixConstants.ClampSpeakerVolume(linearGain);
        }
    }

    public void SetMixTrackPlayoutMuted(bool muted)
    {
        if (_fallback is not null)
        {
            _fallback.SetMixTrackPlayoutMuted(muted);
            return;
        }

        lock (_sync)
        {
            _isMixTrackPlayoutMuted = muted;
        }
    }

    public AudioMixRouteDecision EvaluateAudioTrackRoute(RemoteAudioPublicationDescriptor publication)
    {
        if (_fallback is not null)
        {
            return _fallback.EvaluateAudioTrackRoute(publication);
        }

        lock (_sync)
        {
            var policy = new AudioMixRoutePolicy(
                EffectiveMode: _audioMixStatus.EffectiveMode,
                OwnIdentity: _localIdentity ?? string.Empty,
                MixerIdentity: _configuredMixerIdentity,
                MixTrackName: _configuredMixTrackName,
                SplitIdentities: new HashSet<string>(_audioMixStatus.SplitIdentities, StringComparer.Ordinal),
                E2eeActive: _e2eeStatus.Enabled,
                HasE2eeKey: _e2eeStatus.Enabled,
                MixerPresent: _audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed || _mixTrackSubscribed);
            return policy.Decide(publication);
        }
    }

    private void ResetStaleRoomE2eeIfTargetNonE2eeLocked(JoinTokenResponse token)
    {
        bool targetIsE2ee = token.E2eeEnabled
            || (!string.IsNullOrWhiteSpace(token.E2eeMode)
                && !string.Equals(token.E2eeMode.Trim(), "none", StringComparison.OrdinalIgnoreCase))
            || token.AudioMix?.ParsedReason == AudioMixReason.E2ee;
        if (!targetIsE2ee)
        {
            _e2eeStatus = E2eeStatusSnapshot.Disabled;
        }
    }

    private void ApplyTokenAudioMixMetadataLocked(JoinTokenResponse token)
    {
        _configuredMixerIdentity = token.AudioMix?.ResolvedMixerIdentity ?? AudioMixConstants.DefaultMixerIdentity;
        _configuredMixTrackName = token.AudioMix?.ResolveMixTrackName(token.Identity)
            ?? AudioMixConstants.MixTrackNameFor(token.Identity);
        _mixTrackSubscribed = false;
        _subscribedDirectIdentities.Clear();
    }

    private void ResetAudioMixTrackingLocked()
    {
        _audioMixStatus = AudioMixNativeStatus.Default;
        _configuredMixerIdentity = AudioMixConstants.DefaultMixerIdentity;
        _configuredMixTrackName = string.Empty;
        _mixTrackSubscribed = false;
        _isMixTrackPlayoutMuted = false;
        _subscribedDirectIdentities.Clear();
        _localParticipantGains.Clear();
        _initialAudioMixSpeakers = null;
    }

    private bool TryRefreshAudioMixStatusLocked()
    {
        if (!_audioMixSupported || _handle == nint.Zero)
        {
            return false;
        }

        try
        {
            string? json = _audioMixStatusJsonNative(_handle);
            if (!AudioMixNativeStatus.TryParseJson(json, out AudioMixNativeStatus? parsed) || parsed is null)
            {
                return false;
            }

            if (AudioMixStatusEquals(_audioMixStatus, parsed))
            {
                return false;
            }

            _audioMixStatus = parsed;
            return true;
        }
        catch (EntryPointNotFoundException)
        {
            _audioMixSupported = false;
            return false;
        }
        catch (DllNotFoundException)
        {
            _audioMixSupported = false;
            return false;
        }
    }

    private IReadOnlyList<AudioMixNativeAction> DrainNativeAudioMixActionsLocked()
    {
        if (!_audioMixSupported || _handle == nint.Zero)
        {
            return [];
        }

        try
        {
            string? json = _audioMixPollActionsNative(_handle);
            IReadOnlyList<AudioMixNativeAction> actions = AudioMixNativeAction.ParseActionsJson(json);
            foreach (AudioMixNativeAction action in actions)
            {
                switch (action.Kind)
                {
                    case AudioMixNativeActionKind.SubscribeMix:
                        _mixTrackSubscribed = true;
                        break;
                    case AudioMixNativeActionKind.UnsubscribeMix:
                        _mixTrackSubscribed = false;
                        break;
                    case AudioMixNativeActionKind.SubscribeDirect when !string.IsNullOrWhiteSpace(action.Identity):
                        _subscribedDirectIdentities.Add(action.Identity);
                        break;
                    case AudioMixNativeActionKind.UnsubscribeDirect when !string.IsNullOrWhiteSpace(action.Identity):
                        _subscribedDirectIdentities.Remove(action.Identity);
                        break;
                    case AudioMixNativeActionKind.ApplyLocalGain when !string.IsNullOrWhiteSpace(action.Identity):
                        _localParticipantGains[action.Identity] = action.Gain;
                        break;
                    case AudioMixNativeActionKind.ReturnToMixed:
                    case AudioMixNativeActionKind.FallbackToDirect:
                        _isMixTrackPlayoutMuted = false;
                        break;
                }
            }

            return actions;
        }
        catch (EntryPointNotFoundException)
        {
            _audioMixSupported = false;
            return [];
        }
        catch (DllNotFoundException)
        {
            _audioMixSupported = false;
            return [];
        }
    }

    private static bool AudioMixStatusEquals(AudioMixNativeStatus left, AudioMixNativeStatus right)
    {
        if (left.RequestedMode != right.RequestedMode
            || left.EffectiveMode != right.EffectiveMode
            || left.Reason != right.Reason
            || !string.Equals(left.RawReason, right.RawReason, StringComparison.Ordinal)
            || left.PendingRevision != right.PendingRevision
            || left.AppliedRevision != right.AppliedRevision
            || left.SplitIdentities.Count != right.SplitIdentities.Count)
        {
            return false;
        }

        for (int i = 0; i < left.SplitIdentities.Count; i++)
        {
            if (!string.Equals(left.SplitIdentities[i], right.SplitIdentities[i], StringComparison.Ordinal))
            {
                return false;
            }
        }

        return true;
    }

    private void RaiseAudioMixActionsAvailable(IReadOnlyList<AudioMixNativeAction> actions) =>
        AudioMixActionsAvailable?.Invoke(this, actions);

    private void RaiseStateChanged() => StateChanged?.Invoke(this, EventArgs.Empty);

    private void RaiseSwitchStatusChanged(ChannelSwitchStatus status) =>
        SwitchStatusChanged?.Invoke(this, status);

    private void ThrowIfDisposed() => ObjectDisposedException.ThrowIf(_disposed, this);

    internal sealed record NativeVoiceStateSnapshot(
        VoiceConnectionState ConnectionState,
        string? RoomName,
        string? ChannelId,
        string? Identity,
        bool Muted,
        bool Deafened,
        bool Transmitting,
        IReadOnlyList<ParticipantState> Participants,
        float LocalAudioLevel = 0f,
        LoopbackMode LoopbackMode = LoopbackMode.Off,
        double LoopbackGain = LoopbackDefaults.DefaultGain,
        bool LoopbackUplinkPaused = false,
        float LoopbackAudioLevel = 0f,
        LoopbackTelemetry? LoopbackTelemetry = null,
        bool PttActive = false,
        bool LocalMicPreviewActive = false,
        float LocalMicPreviewLevel = 0f,
        string? AudioProfileWire = null,
        float LocalInputMonitorLevel = 0f,
        float LocalInputMonitorDbfs = MumboVoiceNative.MinMonitorDbfs,
        string? AudioRoleWire = null,
        string? ActiveAecModeWire = null);

    private static float ReadOptionalMonitorDbfs(JsonElement root, string propertyName, float fallbackNormalizedLevel)
    {
        if (root.TryGetProperty(propertyName, out JsonElement el)
            && el.ValueKind == JsonValueKind.Number
            && el.TryGetSingle(out float parsed)
            && float.IsFinite(parsed))
        {
            return Math.Clamp(parsed, MumboVoiceNative.MinMonitorDbfs, 0f);
        }

        float clampedLevel = SanitizeAudioLevel(fallbackNormalizedLevel);
        return MumboVoiceNative.MinMonitorDbfs + (clampedLevel * -MumboVoiceNative.MinMonitorDbfs);
    }
}
