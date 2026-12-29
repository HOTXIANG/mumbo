using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AudioDeviceTests
{
    [Fact]
    public async Task NativeVoiceTransport_ListAndSwitchAudioDevicesAsync_OffloadsOffCallerThread()
    {
        nint fakeHandle = new(77777);
        int listThreadId = -1;
        int setInputThreadId = -1;
        int setOutputThreadId = -1;
        bool failSwitch = false;

        using var transport = new NativeVoiceTransport(
            fakeHandle,
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            stateJsonProvider: () => """{"state":"Disconnected","last_error":"WASAPI endpoint unavailable"}""",
            listAudioDevicesNative: _ =>
            {
                listThreadId = Environment.CurrentManagedThreadId;
                return JsonSerializer.Serialize(new
                {
                    inputs = new[]
                    {
                        new { id = "mic-1", name = "USB Mic", kind = "input", index = 0, is_default = true },
                    },
                    outputs = new[]
                    {
                        new { id = "spk-1", name = "Studio Monitors", kind = "output", index = 0, is_default = true },
                    },
                });
            },
            setInputDeviceNative: (_, _) =>
            {
                setInputThreadId = Environment.CurrentManagedThreadId;
                return failSwitch ? -7 : 0;
            },
            setOutputDeviceNative: (_, _) =>
            {
                setOutputThreadId = Environment.CurrentManagedThreadId;
                return failSwitch ? -8 : 0;
            });

        int callerThreadId = -1;
        AudioDeviceList? devices = null;
        await RunOnDedicatedThreadAsync(() =>
        {
            callerThreadId = Environment.CurrentManagedThreadId;
            devices = transport.ListAudioDevicesAsync().GetAwaiter().GetResult();
            transport.SetInputDeviceAsync("mic-1").GetAwaiter().GetResult();
            transport.SetOutputDeviceAsync("spk-1").GetAwaiter().GetResult();
        });

        Assert.NotNull(devices);
        Assert.Single(devices!.Inputs);
        Assert.Single(devices.Outputs);
        Assert.NotEqual(callerThreadId, listThreadId);
        Assert.NotEqual(callerThreadId, setInputThreadId);
        Assert.NotEqual(callerThreadId, setOutputThreadId);
        Assert.Equal("mic-1", transport.SelectedInputDeviceId);
        Assert.Equal("spk-1", transport.SelectedOutputDeviceId);

        // Native last_error detail is surfaced when switching fails.
        failSwitch = true;
        InvalidOperationException inputEx = await Assert.ThrowsAsync<InvalidOperationException>(
            () => transport.SetInputDeviceAsync("mic-1"));
        Assert.Contains("WASAPI endpoint unavailable", inputEx.Message);
        InvalidOperationException outputEx = await Assert.ThrowsAsync<InvalidOperationException>(
            () => transport.SetOutputDeviceAsync("spk-1"));
        Assert.Contains("WASAPI endpoint unavailable", outputEx.Message);

        // Pre-cancelled token throws immediately.
        using var cts = new CancellationTokenSource();
        cts.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => transport.ListAudioDevicesAsync(cts.Token));
    }

    [Fact]
    public async Task SessionStore_RefreshAndSwitchAudioDevicesAsync_OffloadsOffCallerThread()
    {
        int listThreadId = -1;
        int setInputThreadId = -1;
        int setOutputThreadId = -1;

        var transport = new RecordingVoiceTransport(
            listHandler: () =>
            {
                listThreadId = Environment.CurrentManagedThreadId;
                return new AudioDeviceList(
                    Inputs: [new AudioDeviceInfo("mic-1", "Desk Mic", "input", 0, IsDefault: true)],
                    Outputs: [new AudioDeviceInfo("spk-1", "Headphones", "output", 0, IsDefault: true)]);
            },
            setInputHandler: _ => setInputThreadId = Environment.CurrentManagedThreadId,
            setOutputHandler: _ => setOutputThreadId = Environment.CurrentManagedThreadId);

        using var session = new MumboSessionStore(transport, new StubBookmarkStore());

        int callerThreadId = -1;
        await RunOnDedicatedThreadAsync(() =>
        {
            callerThreadId = Environment.CurrentManagedThreadId;
            session.RefreshAudioDevicesAsync().GetAwaiter().GetResult();
            session.SetInputDeviceAsync("mic-1").GetAwaiter().GetResult();
            session.SetOutputDeviceAsync("spk-1").GetAwaiter().GetResult();
        });

        Assert.NotEqual(callerThreadId, listThreadId);
        Assert.NotEqual(callerThreadId, setInputThreadId);
        Assert.NotEqual(callerThreadId, setOutputThreadId);
        Assert.False(session.IsRefreshingAudioDevices);
        Assert.Null(session.LastAudioDeviceError);
        Assert.Equal("mic-1", session.SelectedInputDeviceId);
        Assert.Equal("spk-1", session.SelectedOutputDeviceId);
    }

    [Fact]
    public async Task SessionStore_RefreshAudioDevicesAsync_UsesFallbackWhenNativeReturnsEmpty()
    {
        var transport = new RecordingVoiceTransport(listHandler: () => AudioDeviceList.Empty);
        var fallback = new StubAudioDeviceEnumerator(new AudioDeviceList(
            Inputs:
            [
                new AudioDeviceInfo("{0.0.1.00000000}.{mic-a}", "WinRT USB Mic", "input", 0, IsDefault: true),
            ],
            Outputs:
            [
                new AudioDeviceInfo("{0.0.0.00000000}.{spk-a}", "WinRT Speakers", "output", 0, IsDefault: true),
                new AudioDeviceInfo("{0.0.0.00000000}.{spk-b}", "WinRT Headset", "output", 1, IsDefault: false),
            ]));

        using var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDeviceEnumerator: fallback);

        await session.RefreshAudioDevicesAsync();

        Assert.Equal(1, fallback.EnumerateCalls);
        Assert.Single(session.InputDevices);
        Assert.Equal("WinRT USB Mic", session.InputDevices[0].Name);
        Assert.Equal(2, session.OutputDevices.Count);
        Assert.Null(session.LastAudioDeviceError);
        Assert.NotNull(session.AudioDeviceStatusMessage);
        Assert.Contains("fallback", session.AudioDeviceStatusMessage!, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task SessionStore_RefreshAudioDevicesAsync_MergesPartialNativeWithFallback()
    {
        var transport = new RecordingVoiceTransport(listHandler: () => new AudioDeviceList(
            Inputs: [new AudioDeviceInfo("native-mic", "Native Mic", "input", 0, IsDefault: true)],
            Outputs: []));

        var fallback = new StubAudioDeviceEnumerator(new AudioDeviceList(
            Inputs: [new AudioDeviceInfo("winrt-mic", "WinRT Mic", "input", 0, IsDefault: true)],
            Outputs: [new AudioDeviceInfo("winrt-spk", "WinRT Speakers", "output", 0, IsDefault: true)]));

        using var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDeviceEnumerator: fallback);

        await session.RefreshAudioDevicesAsync();

        // Native inputs are kept; missing outputs are filled from fallback.
        Assert.Single(session.InputDevices);
        Assert.Equal("native-mic", session.InputDevices[0].Id);
        Assert.Single(session.OutputDevices);
        Assert.Equal("winrt-spk", session.OutputDevices[0].Id);
        Assert.Null(session.LastAudioDeviceError);
    }

    [Fact]
    public async Task SessionStore_RefreshAudioDevicesAsync_FallsBackAndSurfacesErrorWhenNativeThrows()
    {
        var transport = new RecordingVoiceTransport(
            listHandler: () => throw new InvalidOperationException("COM STA initialization failed"));

        var fallback = new StubAudioDeviceEnumerator(new AudioDeviceList(
            Inputs: [new AudioDeviceInfo("winrt-mic", "WinRT Mic", "input", 0, IsDefault: true)],
            Outputs: [new AudioDeviceInfo("winrt-spk", "WinRT Speakers", "output", 0, IsDefault: true)]));

        using var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDeviceEnumerator: fallback);

        await session.RefreshAudioDevicesAsync();

        Assert.Single(session.InputDevices);
        Assert.Single(session.OutputDevices);
        Assert.Equal("COM STA initialization failed", session.LastAudioDeviceError);
        Assert.NotNull(session.AudioDeviceStatusMessage);
        Assert.Contains("COM STA initialization failed", session.AudioDeviceStatusMessage!);
        Assert.Contains("fallback", session.AudioDeviceStatusMessage!, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task SessionStore_RefreshAudioDevicesAsync_SurfacesErrorWhenBothNativeAndFallbackFail()
    {
        var transport = new RecordingVoiceTransport(
            listHandler: () => throw new InvalidOperationException("Native audio failure"));
        var fallback = new StubAudioDeviceEnumerator(
            enumerateHandler: () => throw new InvalidOperationException("WinRT enumeration failure"));

        using var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDeviceEnumerator: fallback);

        await session.RefreshAudioDevicesAsync();

        Assert.Empty(session.InputDevices);
        Assert.Empty(session.OutputDevices);
        Assert.False(session.IsRefreshingAudioDevices);
        Assert.NotNull(session.LastAudioDeviceError);
        Assert.Contains("Native audio failure", session.LastAudioDeviceError!);
        Assert.Contains("WinRT enumeration failure", session.LastAudioDeviceError!);
        Assert.NotNull(session.AudioDeviceStatusMessage);
        Assert.Contains("Native audio failure", session.AudioDeviceStatusMessage!);
    }

    [Fact]
    public async Task SessionStore_AudioDeviceEnumerator_DevicesChangedTriggersRefreshAndUnsubscribesOnDispose()
    {
        var transport = new RecordingVoiceTransport(listHandler: () => AudioDeviceList.Empty);
        var fallback = new StubAudioDeviceEnumerator(new AudioDeviceList(
            Inputs: [new AudioDeviceInfo("mic-1", "Mic 1", "input", 0, IsDefault: true)],
            Outputs: [new AudioDeviceInfo("spk-1", "Spk 1", "output", 0, IsDefault: true)]));

        var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDeviceEnumerator: fallback);

        await session.RefreshAudioDevicesAsync();
        Assert.Single(session.InputDevices);

        var updatedTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        session.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(MumboSessionStore.InputDevices) && session.InputDevices.Count == 2)
            {
                updatedTcs.TrySetResult();
            }
        };

        fallback.SetDevices(new AudioDeviceList(
            Inputs:
            [
                new AudioDeviceInfo("mic-1", "Mic 1", "input", 0, IsDefault: true),
                new AudioDeviceInfo("mic-2", "USB Mic", "input", 1, IsDefault: false),
            ],
            Outputs: [new AudioDeviceInfo("spk-1", "Spk 1", "output", 0, IsDefault: true)]));
        fallback.RaiseDevicesChanged();

        await updatedTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(2, session.InputDevices.Count);

        int callsBeforeDispose = fallback.EnumerateCalls;
        session.Dispose();
        fallback.RaiseDevicesChanged();
        await Task.Delay(50);
        Assert.Equal(callsBeforeDispose, fallback.EnumerateCalls);
    }

    [Fact]
    public async Task SessionStore_RestoreAudioDevicePreferencesAsync_DoesNotClobberOnTransientEmptyEnumeration()
    {
        var transport = new RecordingVoiceTransport(listHandler: () => AudioDeviceList.Empty);
        var prefStore = new StubAudioDevicePreferenceStore(
            new AudioDevicePreferences(InputDeviceId: "saved-mic", OutputDeviceId: "saved-spk"));

        using var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDevicePreferenceStore: prefStore);

        await session.RestoreAudioDevicePreferencesAsync();

        Assert.Equal("saved-mic", session.SelectedInputDeviceId);
        Assert.Equal("saved-spk", session.SelectedOutputDeviceId);
        Assert.Null(session.LatestToast);
        Assert.NotNull(session.AudioDeviceStatusMessage);
        Assert.Contains("No audio", session.AudioDeviceStatusMessage!);
    }

    [Fact]
    public async Task SessionStore_SetInputAndOutputDeviceAsync_PersistsSelectionAndSurfacesSwitchErrors()
    {
        bool failSwitch = false;
        var transport = new RecordingVoiceTransport(
            listHandler: () => new AudioDeviceList(
                Inputs:
                [
                    new AudioDeviceInfo("mic-1", "Built-in Mic", "input", 0, IsDefault: true),
                    new AudioDeviceInfo("mic-2", "USB Mic", "input", 1, IsDefault: false),
                ],
                Outputs:
                [
                    new AudioDeviceInfo("spk-1", "Speakers", "output", 0, IsDefault: true),
                    new AudioDeviceInfo("spk-2", "Headset", "output", 1, IsDefault: false),
                ]),
            setInputHandler: id =>
            {
                if (failSwitch && id is not null)
                {
                    throw new InvalidOperationException("Input device busy");
                }
            },
            setOutputHandler: id =>
            {
                if (failSwitch && id is not null)
                {
                    throw new InvalidOperationException("Output device busy");
                }
            });

        var prefStore = new StubAudioDevicePreferenceStore();
        using var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDevicePreferenceStore: prefStore);

        await session.RefreshAudioDevicesAsync();
        await session.SetInputDeviceAsync("mic-2");
        await session.SetOutputDeviceAsync("spk-2");

        Assert.Equal("mic-2", session.SelectedInputDeviceId);
        Assert.Equal("spk-2", session.SelectedOutputDeviceId);
        Assert.Equal("mic-2", prefStore.Saved?.InputDeviceId);
        Assert.Equal("spk-2", prefStore.Saved?.OutputDeviceId);
        Assert.Null(session.LastAudioDeviceError);

        failSwitch = true;
        await session.SetInputDeviceAsync("mic-1");
        Assert.Null(session.SelectedInputDeviceId);
        Assert.Equal("Input device busy", session.LastAudioDeviceError);
        Assert.NotNull(session.AudioDeviceStatusMessage);
        Assert.Contains("Input device busy", session.AudioDeviceStatusMessage!);
        Assert.Equal(ToastSeverity.Warning, session.LatestToast?.Severity);

        await session.SetOutputDeviceAsync("spk-1");
        Assert.Null(session.SelectedOutputDeviceId);
        Assert.Equal("Output device busy", session.LastAudioDeviceError);
        Assert.NotNull(session.AudioDeviceStatusMessage);
        Assert.Contains("Output device busy", session.AudioDeviceStatusMessage!);
    }

    [Fact]
    public void AudioDeviceInfo_SystemDefaultSentinelHelpers_NeverProduceBlankSelection()
    {
        IReadOnlyList<AudioDeviceInfo> devices =
        [
            new AudioDeviceInfo("mic-1", "Studio Mic", "input", 0, IsDefault: true),
            new AudioDeviceInfo("mic-2", "USB Mic", "input", 1, IsDefault: false),
        ];

        Assert.True(AudioDeviceInfo.IsSystemDefaultSelection(null));
        Assert.True(AudioDeviceInfo.IsSystemDefaultSelection(""));
        Assert.True(AudioDeviceInfo.IsSystemDefaultSelection(AudioDeviceInfo.SystemDefaultId));
        Assert.False(AudioDeviceInfo.IsSystemDefaultSelection("mic-1"));

        Assert.Equal(AudioDeviceInfo.SystemDefaultId, AudioDeviceInfo.PickerSelection(null, devices));
        Assert.Equal(AudioDeviceInfo.SystemDefaultId, AudioDeviceInfo.PickerSelection("unplugged-mic", devices));
        Assert.Equal("mic-2", AudioDeviceInfo.PickerSelection("mic-2", devices));

        Assert.Null(AudioDeviceInfo.ResolveSelectedDeviceId(AudioDeviceInfo.SystemDefaultId, devices));
        Assert.Null(AudioDeviceInfo.ResolveSelectedDeviceId("unplugged-mic", devices));
        Assert.Equal("mic-2", AudioDeviceInfo.ResolveSelectedDeviceId("mic-2", devices));

        Assert.Equal("mic-1", AudioDeviceInfo.ResolveEffectiveDevice(null, devices)?.Id);
        Assert.Equal("mic-2", AudioDeviceInfo.ResolveEffectiveDevice("mic-2", devices)?.Id);
        Assert.Equal("System Default (Studio Mic)", AudioDeviceInfo.SystemDefaultDisplayLabel(devices));
        Assert.Equal("System Default", AudioDeviceInfo.SystemDefaultDisplayLabel([]));
    }

    [Fact]
    public async Task AudioQuality_NativeTransportAndSessionStore_SyncsBitrateHiResAndPostVadAgc()
    {
        nint fakeHandle = new(88888);
        var calls = new List<(uint Bitrate, bool HiRes, bool PostVadAgc)>();
        bool failQuality = false;

        using var transport = new NativeVoiceTransport(
            fakeHandle,
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            stateJsonProvider: () => """{"state":"Disconnected","last_error":"quality unsupported"}""",
            setAudioQualityNative: (_, bps, hiRes, agc) =>
            {
                calls.Add((bps, hiRes, agc));
                return failQuality ? -5 : 0;
            });

        using var session = new MumboSessionStore(transport, new StubBookmarkStore());

        Assert.Equal(AudioQualityDefaults.DefaultBitrateBps, session.AudioBitrateBps);
        Assert.Equal(128_000u, session.AudioBitrateBps);
        Assert.False(session.HiResAudioEnabled);
        Assert.True(session.AutoGainControlEnabled);
        Assert.True(session.IsEffectivePostVadAgcEnabled);
        Assert.Equal("128 kbps (Default)", AudioQualityDefaults.FormatBitrateTierLabel(128_000));
        Assert.Equal("256 kbps", AudioQualityDefaults.FormatBitrateTierLabel(256_000));
        Assert.Contains(32_000u, AudioQualityDefaults.SupportedBitrateTiersBps);
        Assert.Contains(510_000u, AudioQualityDefaults.SupportedBitrateTiersBps);

        await session.SetAudioBitrateBpsAsync(256_000);
        Assert.Equal(256_000u, session.AudioBitrateBps);
        Assert.Equal((256_000u, false, true), calls[^1]);

        // Enabling Hi-Res bypasses post-VAD AGC in native call while preserving user preference.
        await session.SetHiResAudioEnabledAsync(true);
        Assert.True(session.HiResAudioEnabled);
        Assert.True(session.AutoGainControlEnabled);
        Assert.False(session.IsEffectivePostVadAgcEnabled);
        Assert.Equal((256_000u, true, false), calls[^1]);

        // Disabling Hi-Res re-enables post-VAD AGC automatically.
        await session.SetHiResAudioEnabledAsync(false);
        Assert.False(session.HiResAudioEnabled);
        Assert.True(session.IsEffectivePostVadAgcEnabled);
        Assert.Equal((256_000u, false, true), calls[^1]);

        // Passing 0 resets to 128 kbps default.
        await session.SetAudioQualityAsync(0, false, false);
        Assert.Equal(128_000u, session.AudioBitrateBps);
        Assert.False(session.AutoGainControlEnabled);
        Assert.Equal((128_000u, false, false), calls[^1]);

        // Native 0 reset semantics directly on NativeVoiceTransport.
        await transport.SetAudioQualityAsync(0, false, true);
        Assert.Equal(128_000u, transport.AudioBitrateBps);
        Assert.Equal((0u, false, true), calls[^1]);

        // Clamping out-of-range bitrates to [12_000, 510_000].
        await transport.SetAudioQualityAsync(999_000, false, true);
        Assert.Equal(510_000u, transport.AudioBitrateBps);
        Assert.Equal((510_000u, false, true), calls[^1]);

        // Native error surfaces last_error detail.
        failQuality = true;
        InvalidOperationException ex = await Assert.ThrowsAsync<InvalidOperationException>(
            () => transport.SetAudioQualityAsync(64_000, false, true));
        Assert.Contains("quality unsupported", ex.Message);
    }

    [Fact]
    public async Task SessionStore_UnpluggedPinnedDevice_FallsBackToSystemDefaultOnRefresh()
    {
        var devices = new AudioDeviceList(
            Inputs:
            [
                new AudioDeviceInfo("mic-1", "Built-in Mic", "input", 0, IsDefault: true),
                new AudioDeviceInfo("mic-usb", "USB Mic", "input", 1, IsDefault: false),
            ],
            Outputs:
            [
                new AudioDeviceInfo("spk-1", "Built-in Speakers", "output", 0, IsDefault: true),
            ]);

        var transport = new RecordingVoiceTransport(listHandler: () => devices);
        using var session = new MumboSessionStore(transport, new StubBookmarkStore());

        await session.RefreshAudioDevicesAsync();
        await session.SetInputDeviceAsync("mic-usb");
        Assert.Equal("mic-usb", session.SelectedInputDeviceId);

        // Simulate unplugging USB Mic.
        devices = new AudioDeviceList(
            Inputs: [new AudioDeviceInfo("mic-1", "Built-in Mic", "input", 0, IsDefault: true)],
            Outputs: devices.Outputs);
        await session.RefreshAudioDevicesAsync();
        Assert.Null(session.SelectedInputDeviceId);

        // Selecting explicit System Default sentinel stores null.
        await session.SetInputDeviceAsync(AudioDeviceInfo.SystemDefaultId);
        Assert.Null(session.SelectedInputDeviceId);
    }

    [Fact]
    public void AudioQualityProfile_HelpersAndClamping_MatchVoiceEngineContract()
    {
        Assert.Equal(12_000u, AudioQualityDefaults.LowBandwidthBitrateBps);
        Assert.Equal(128_000u, AudioQualityDefaults.VoiceBitrateBps);
        Assert.Equal(256_000u, AudioQualityDefaults.MusicHiFiBitrateBps);

        Assert.Equal("low_bandwidth", AudioQualityDefaults.ToWireName(AudioQualityProfile.LowBandwidth));
        Assert.Equal("voice", AudioQualityDefaults.ToWireName(AudioQualityProfile.Voice));
        Assert.Equal("music_hifi", AudioQualityDefaults.ToWireName(AudioQualityProfile.MusicHiFi));
        Assert.Equal("custom", AudioQualityDefaults.ToWireName(AudioQualityProfile.Custom));

        Assert.Equal("low_bandwidth", AudioQualityDefaults.ToVoiceEngineProfileWireName(AudioQualityProfile.LowBandwidth, false));
        Assert.Equal("voice", AudioQualityDefaults.ToVoiceEngineProfileWireName(AudioQualityProfile.Voice, false));
        Assert.Equal("music_hifi", AudioQualityDefaults.ToVoiceEngineProfileWireName(AudioQualityProfile.MusicHiFi, true));
        Assert.Equal("voice", AudioQualityDefaults.ToVoiceEngineProfileWireName(AudioQualityProfile.Custom, false));
        Assert.Equal("music_hifi", AudioQualityDefaults.ToVoiceEngineProfileWireName(AudioQualityProfile.Custom, true));

        Assert.Equal(AudioQualityProfile.LowBandwidth, AudioQualityDefaults.ParseProfile("LOW_BANDWIDTH"));
        Assert.Equal(AudioQualityProfile.Voice, AudioQualityDefaults.ParseProfile("voice"));
        Assert.Equal(AudioQualityProfile.MusicHiFi, AudioQualityDefaults.ParseProfile(" music_hifi "));
        Assert.Equal(AudioQualityProfile.Custom, AudioQualityDefaults.ParseProfile("custom"));
        Assert.Equal(AudioQualityProfile.Voice, AudioQualityDefaults.ParseProfile(null));
        Assert.Equal(AudioQualityProfile.Voice, AudioQualityDefaults.ParseProfile(""));
        Assert.Equal(AudioQualityProfile.Voice, AudioQualityDefaults.ParseProfile("unknown"));

        Assert.Equal(AudioQualityProfile.LowBandwidth, AudioQualityDefaults.InferProfile(12_000, false));
        Assert.Equal(AudioQualityProfile.Voice, AudioQualityDefaults.InferProfile(128_000, false));
        Assert.Equal(AudioQualityProfile.MusicHiFi, AudioQualityDefaults.InferProfile(256_000, true));
        Assert.Equal(AudioQualityProfile.Custom, AudioQualityDefaults.InferProfile(128_000, true));
        Assert.Equal(AudioQualityProfile.Custom, AudioQualityDefaults.InferProfile(192_000, false));

        Assert.Equal((12_000u, false), AudioQualityDefaults.GetPresetValues(AudioQualityProfile.LowBandwidth, 192_000, true));
        Assert.Equal((128_000u, false), AudioQualityDefaults.GetPresetValues(AudioQualityProfile.Voice, 192_000, true));
        Assert.Equal((256_000u, true), AudioQualityDefaults.GetPresetValues(AudioQualityProfile.MusicHiFi, 64_000, false));
        Assert.Equal((12_000u, false), AudioQualityDefaults.GetPresetValues(AudioQualityProfile.Custom, 1_000, false));
        Assert.Equal((510_000u, true), AudioQualityDefaults.GetPresetValues(AudioQualityProfile.Custom, 900_000, true));

        Assert.Equal("Low Bandwidth (12 kbps)", AudioQualityDefaults.FormatProfileLabel(AudioQualityProfile.LowBandwidth));
        Assert.Equal("Voice (128 kbps)", AudioQualityDefaults.FormatProfileLabel(AudioQualityProfile.Voice));
        Assert.Equal("Music / Hi-Fi (256 kbps)", AudioQualityDefaults.FormatProfileLabel(AudioQualityProfile.MusicHiFi));
        Assert.Equal("Custom", AudioQualityDefaults.FormatProfileLabel(AudioQualityProfile.Custom));

        string summary = AudioQualityDefaults.FormatEffectiveSummary(
            AudioQualityProfile.MusicHiFi,
            256_000,
            hiResAudio: true,
            effectivePostVadAgc: false);
        Assert.Contains("256 kbps", summary);
        Assert.Contains("Hi-Res", summary);
    }

    [Fact]
    public async Task SessionStore_AudioQualityPreferences_PersistAndRestoreAcrossRestart()
    {
        var prefStore = new StubAudioDevicePreferenceStore();
        var firstTransport = new MockVoiceTransport();
        using (var firstSession = new MumboSessionStore(
            firstTransport,
            new StubBookmarkStore(),
            audioDevicePreferenceStore: prefStore))
        {
            await firstSession.SetAudioQualityProfileAsync(AudioQualityProfile.MusicHiFi);
            Assert.Equal(AudioQualityProfile.MusicHiFi, firstSession.AudioQualityProfile);
            Assert.Equal(256_000u, firstSession.AudioBitrateBps);
            Assert.True(firstSession.HiResAudioEnabled);
            Assert.Equal("music_hifi", prefStore.Saved?.AudioProfile);
            Assert.Equal(256_000u, prefStore.Saved?.AudioBitrateBps);
            Assert.True(prefStore.Saved?.HiResAudioEnabled);
            Assert.True(prefStore.Saved?.AutoGainControlEnabled);

            await firstSession.SetAudioBitrateBpsAsync(320_000);
            await firstSession.SetAutoGainControlEnabledAsync(false);
            Assert.Equal(AudioQualityProfile.Custom, firstSession.AudioQualityProfile);
            Assert.Equal("custom", prefStore.Saved?.AudioProfile);
            Assert.Equal(320_000u, prefStore.Saved?.AudioBitrateBps);
            Assert.False(prefStore.Saved?.AutoGainControlEnabled);
        }

        // Simulate restart with fresh transport and session store.
        var restoredTransport = new MockVoiceTransport();
        using var restoredSession = new MumboSessionStore(
            restoredTransport,
            new StubBookmarkStore(),
            audioDevicePreferenceStore: prefStore);
        await restoredSession.RestoreAudioDevicePreferencesAsync();

        Assert.Equal(AudioQualityProfile.Custom, restoredSession.AudioQualityProfile);
        Assert.Equal(320_000u, restoredSession.AudioBitrateBps);
        Assert.True(restoredSession.HiResAudioEnabled);
        Assert.False(restoredSession.AutoGainControlEnabled);
        Assert.Equal(AudioQualityProfile.Custom, restoredTransport.AudioQualityProfile);
        Assert.Equal(320_000u, restoredTransport.AudioBitrateBps);
        Assert.True(restoredTransport.HiResAudioEnabled);
        Assert.False(restoredTransport.AutoGainControlEnabled);
    }

    [Fact]
    public async Task AudioDevicePreferences_LegacyJsonDeserializesWithDefaults()
    {
        const string legacyJson = """{"input_device_id":"mic-legacy","output_device_id":"spk-legacy"}""";
        AudioDevicePreferences? parsed = JsonSerializer.Deserialize<AudioDevicePreferences>(legacyJson);
        Assert.NotNull(parsed);
        Assert.Equal("mic-legacy", parsed!.InputDeviceId);
        Assert.Equal("spk-legacy", parsed.OutputDeviceId);
        Assert.Null(parsed.AudioProfile);
        Assert.Null(parsed.AudioBitrateBps);
        Assert.Null(parsed.HiResAudioEnabled);
        Assert.Null(parsed.AutoGainControlEnabled);
        Assert.Null(parsed.AudioRole);

        var prefStore = new StubAudioDevicePreferenceStore(parsed);
        var transport = new RecordingVoiceTransport(listHandler: () => AudioDeviceList.Empty);
        using var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDevicePreferenceStore: prefStore);
        await session.RestoreAudioDevicePreferencesAsync();

        Assert.Equal(AudioQualityProfile.Voice, session.AudioQualityProfile);
        Assert.Equal(AudioQualityDefaults.DefaultBitrateBps, session.AudioBitrateBps);
        Assert.False(session.HiResAudioEnabled);
        Assert.True(session.AutoGainControlEnabled);
        Assert.Equal(AudioRole.NonDuckingMedia, session.AudioRole);
        Assert.Equal(ActiveAecMode.None, session.ActiveAecMode);
    }

    [Fact]
    public async Task NativeVoiceTransport_ConnectAndSwitchConnect_EmitValidOptionsJson()
    {
        nint fakeHandle = new(99999);
        string? lastConnectJson = null;
        string? lastSwitchConnectJson = null;

        using var transport = new NativeVoiceTransport(
            fakeHandle,
            connectNative: (_, json) =>
            {
                lastConnectJson = json;
                return 0;
            },
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            switchBeginNative: (_, _, _, _) => 1UL,
            switchConnectNative: (_, _, json) =>
            {
                lastSwitchConnectJson = json;
                return 0;
            });

        await transport.SetAudioQualityAsync(256_000, hiResAudio: true, postVadAgcEnabled: false);
        Assert.Equal(AudioQualityProfile.MusicHiFi, transport.AudioQualityProfile);

        var token = new JoinTokenResponse(
            Url: "wss://livekit.example.com",
            Token: "tok-test",
            ChannelId: "ch-1",
            RoomName: "mumbo-ch-1",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2030-01-01T00:00:00Z",
            E2eeEnabled: true,
            E2eeMode: "sframe_ratchet",
            AllowScreenShare: true,
            AllowVideo: false);

        await transport.ConnectAsync(token);
        Assert.NotNull(lastConnectJson);
        AssertValidConnectOptions(
            lastConnectJson!,
            expectedProfile: "music_hifi",
            expectedBitrate: 256_000,
            expectedHiRes: true,
            expectedAgc: false);

        // Custom bitrate with Hi-Res off emits "voice" to the native voice engine.
        await transport.SetAudioQualityAsync(192_000, hiResAudio: false, postVadAgcEnabled: true);
        Assert.Equal(AudioQualityProfile.Custom, transport.AudioQualityProfile);

        ulong gen = await transport.BeginChannelSwitchAsync("ch-2", "mumbo-ch-2", token.Url);
        Assert.Equal(1UL, gen);
        bool switched = await transport.ConnectChannelSwitchAsync(gen, token with { ChannelId = "ch-2", RoomName = "mumbo-ch-2" });
        Assert.True(switched);
        Assert.NotNull(lastSwitchConnectJson);
        AssertValidConnectOptions(
            lastSwitchConnectJson!,
            expectedProfile: "voice",
            expectedBitrate: 192_000,
            expectedHiRes: false,
            expectedAgc: true);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("voice")]
    [InlineData("music_hifi")]
    public async Task NativeVoiceTransport_ForwardsRoomPresetAndKeepsUserTargetAcrossSwitches(string? conflictingProfile)
    {
        const string response = """
            {
              "url":"wss://livekit.example.com","token":"tok-test","channel_id":"ch-1",
              "room_name":"mumbo-ch-1","identity":"alice","display_name":"Alice",
              "expires_at":"2030-01-01T00:00:00Z","audio_profile":"voice",
              "audio_preset":{
                "profile":"voice","max_bitrate_bps":48000,"stereo":false,"dtx":true,
                "red":true,"in_band_fec":true,"sample_rate_hz":48000,
                "recommended_aec":true,"recommended_ns":true,"recommended_agc":false,
                "noise_cancellation_mode":"webrtc_ns"
              }
            }
            """;
        var token = JsonSerializer.Deserialize<JoinTokenResponse>(response)!;
        Assert.Equal("voice", token.AudioProfile);
        Assert.Equal(48_000u, token.AudioPreset?.MaxBitrateBps);
        JsonElement options = default;
        int CaptureOptions(string json)
        {
            using JsonDocument payload = JsonDocument.Parse(json);
            options = payload.RootElement.GetProperty("options").Clone();
            return 0;
        }

        using var transport = new NativeVoiceTransport(
            new nint(99997),
            connectNative: (_, json) => CaptureOptions(json),
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            switchBeginNative: (_, _, _, _) => 1UL,
            switchConnectNative: (_, _, json) => CaptureOptions(json));

        await transport.SetAudioQualityAsync(256_000, hiResAudio: true, postVadAgcEnabled: false);
        await transport.ConnectAsync(token);
        Assert.Equal("voice", options.GetProperty("audio_profile").GetString());
        JsonElement preset = options.GetProperty("audio_preset");
        Assert.Equal(48_000u, preset.GetProperty("max_bitrate_bps").GetUInt32());
        Assert.True(preset.GetProperty("in_band_fec").GetBoolean());
        Assert.Equal("webrtc_ns", preset.GetProperty("noise_cancellation_mode").GetString());
        Assert.Equal(256_000u, options.GetProperty("target_bitrate_bps").GetUInt32());
        Assert.True(options.GetProperty("hi_res_audio").GetBoolean());

        var next = token with
        {
            ChannelId = "ch-2", RoomName = "mumbo-ch-2", AudioProfile = "low_bandwidth",
            AudioPreset = conflictingProfile is null ? null : token.AudioPreset! with { Profile = conflictingProfile },
        };
        ulong generation = await transport.BeginChannelSwitchAsync(next.ChannelId, next.RoomName, next.Url);
        Assert.True(await transport.ConnectChannelSwitchAsync(generation, next));
        Assert.Equal("low_bandwidth", options.GetProperty("audio_profile").GetString());
        Assert.Equal(JsonValueKind.Null, options.GetProperty("audio_preset").ValueKind);
        Assert.Equal(256_000u, options.GetProperty("target_bitrate_bps").GetUInt32());
        Assert.Equal(AudioQualityProfile.MusicHiFi, transport.AudioQualityProfile);
        Assert.Equal(256_000u, transport.AudioBitrateBps);
    }

    [Fact]
    public async Task NativeVoiceTransport_RoomSnapshotDoesNotLeakIntoLegacyJoin()
    {
        string? payload = null;
        string? state = """{"state":"Connected","channel_id":"ch-1","room_name":"mumbo-ch-1","identity":"alice","audio_profile":"low_bandwidth"}""";
        using var transport = new NativeVoiceTransport(
            new nint(99996),
            connectNative: (_, json) => { payload = json; return 0; },
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            stateJsonProvider: () => state);
        var token = new JoinTokenResponse(
            "wss://livekit.example.com", "tok-test", "ch-1", "mumbo-ch-1", "alice", "Alice",
            "2030-01-01T00:00:00Z", AudioProfile: "low_bandwidth");
        await transport.ConnectAsync(token);
        AssertValidConnectOptions(payload!, "low_bandwidth", 128_000, false, true);
        Assert.Equal(AudioQualityProfile.Voice, transport.AudioQualityProfile);

        state = null;
        await transport.ConnectAsync(token with { ChannelId = "ch-2", RoomName = "mumbo-ch-2", AudioProfile = null });
        AssertValidConnectOptions(payload!, "voice", 128_000, false, true);
    }

    [Fact]
    public async Task NativeVoiceTransport_StaleNativeAudioProfile_DoesNotRevertLocalOverride()
    {
        nint fakeHandle = new(99998);
        string? lastConnectJson = null;
        string stateJson = """{"state":"Connected","channel_id":"ch-1","room_name":"mumbo-ch-1","identity":"alice","audio_profile":"voice"}""";

        using var transport = new NativeVoiceTransport(
            fakeHandle,
            connectNative: (_, json) =>
            {
                lastConnectJson = json;
                return 0;
            },
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            stateJsonProvider: () => stateJson);

        // Before any local override, native snapshot profile is adopted.
        Assert.True(transport.SyncFromNativeState());
        Assert.Equal(AudioQualityProfile.Voice, transport.AudioQualityProfile);

        // After explicit local override, a stale native "voice" snapshot must not revert MusicHiFi.
        await transport.SetAudioQualityAsync(256_000, hiResAudio: true, postVadAgcEnabled: true);
        Assert.Equal(AudioQualityProfile.MusicHiFi, transport.AudioQualityProfile);

        stateJson = """{"state":"Connected","channel_id":"ch-1","room_name":"mumbo-ch-1","identity":"alice","audio_profile":"voice","muted":false,"deafened":false}""";
        transport.SyncFromNativeState();
        Assert.Equal(AudioQualityProfile.MusicHiFi, transport.AudioQualityProfile);

        // Subsequent reconnect must still emit the overridden "music_hifi" profile.
        var token = new JoinTokenResponse(
            Url: "wss://livekit.example.com",
            Token: "tok-test",
            ChannelId: "ch-2",
            RoomName: "mumbo-ch-2",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2030-01-01T00:00:00Z");
        await transport.ConnectAsync(token);
        Assert.NotNull(lastConnectJson);
        AssertValidConnectOptions(
            lastConnectJson!,
            expectedProfile: "music_hifi",
            expectedBitrate: 256_000,
            expectedHiRes: true,
            expectedAgc: true);
    }

    private static void AssertValidConnectOptions(
        string payloadJson,
        string expectedProfile,
        uint expectedBitrate,
        bool expectedHiRes,
        bool expectedAgc)
    {
        using JsonDocument doc = JsonDocument.Parse(payloadJson);
        JsonElement root = doc.RootElement;
        Assert.Equal("wss://livekit.example.com", root.GetProperty("url").GetString());
        Assert.True(root.TryGetProperty("options", out JsonElement opts));
        Assert.Equal(expectedProfile, opts.GetProperty("audio_profile").GetString());
        Assert.Equal(expectedBitrate, opts.GetProperty("target_bitrate_bps").GetUInt32());
        Assert.Equal(expectedHiRes, opts.GetProperty("hi_res_audio").GetBoolean());
        Assert.Equal(expectedAgc, opts.GetProperty("auto_gain_control").GetBoolean());
        // Required non-default Rust VoiceMediaOptions fields must always be present.
        Assert.True(opts.TryGetProperty("muted", out _));
        Assert.True(opts.TryGetProperty("deafened", out _));
        Assert.True(opts.TryGetProperty("echo_cancellation", out _));
        Assert.True(opts.TryGetProperty("noise_suppression", out _));
        Assert.True(opts.TryGetProperty("e2ee_enabled", out _));
        Assert.True(opts.TryGetProperty("e2ee_mode", out _));
        Assert.True(opts.TryGetProperty("allow_screen_share", out _));
        Assert.True(opts.TryGetProperty("allow_video", out _));
        Assert.True(opts.TryGetProperty("auto_reconnect", out _));
        Assert.True(opts.TryGetProperty("force_relay", out _));
        Assert.True(opts.TryGetProperty("audio_role", out _));
    }

    [Fact]
    public void AudioRoleDefaults_LookupOrderEndpointCheckAndReadout_MatchContract()
    {
        // NonDuckingMedia queries Default (eConsole) first, falling back to Communications only when empty.
        var nonDuckingCalls = new List<AudioDeviceRoleLookup>();
        string? resolved = AudioRoleDefaults.ResolveDefaultDeviceId(
            AudioRole.NonDuckingMedia,
            role =>
            {
                nonDuckingCalls.Add(role);
                return role == AudioDeviceRoleLookup.Default
                    ? @"\\?\SWD#MMDEVAPI#{0.0.1.00000000}.{econsole-mic}#{2eef81be-33fa-4800-9670-1cd474972c3f}"
                    : "{0.0.1.00000000}.{comms-mic}";
            },
            id =>
            {
                int idx = id.IndexOf("MMDEVAPI#", StringComparison.OrdinalIgnoreCase);
                if (idx >= 0)
                {
                    int start = idx + "MMDEVAPI#".Length;
                    int end = id.IndexOf('#', start);
                    return end >= 0 ? id[start..end] : id[start..];
                }

                return id;
            });
        Assert.Equal("{0.0.1.00000000}.{econsole-mic}", resolved);
        Assert.Equal([AudioDeviceRoleLookup.Default], nonDuckingCalls);

        // Fallback to Communications when Default is blank.
        nonDuckingCalls.Clear();
        string? fallbackResolved = AudioRoleDefaults.ResolveDefaultDeviceId(
            AudioRole.NonDuckingMedia,
            role =>
            {
                nonDuckingCalls.Add(role);
                return role == AudioDeviceRoleLookup.Default ? "   " : "{0.0.1.00000000}.{comms-mic}";
            });
        Assert.Equal("{0.0.1.00000000}.{comms-mic}", fallbackResolved);
        Assert.Equal([AudioDeviceRoleLookup.Default, AudioDeviceRoleLookup.Communications], nonDuckingCalls);

        // SystemCallMode queries Communications first.
        var callModeCalls = new List<AudioDeviceRoleLookup>();
        string? commsResolved = AudioRoleDefaults.ResolveDefaultDeviceId(
            AudioRole.SystemCallMode,
            role =>
            {
                callModeCalls.Add(role);
                return role == AudioDeviceRoleLookup.Communications
                    ? "{0.0.0.00000000}.{comms-spk}"
                    : "{0.0.0.00000000}.{econsole-spk}";
            });
        Assert.Equal("{0.0.0.00000000}.{comms-spk}", commsResolved);
        Assert.Equal([AudioDeviceRoleLookup.Communications], callModeCalls);

        // Headless host exception returns null safely.
        Assert.Null(AudioRoleDefaults.ResolveDefaultDeviceId(
            AudioRole.NonDuckingMedia,
            _ => throw new InvalidOperationException("Windows Audio service disabled")));

        // WASAPI endpoint check matches Rust extract_wasapi_endpoint_id.
        Assert.True(AudioRoleDefaults.IsWasapiEndpointId("{0.0.1.00000000}.{11111111-1111-1111-1111-111111111111}"));
        Assert.True(AudioRoleDefaults.IsWasapiEndpointId("{0.0.0.00000000}.{22222222-2222-2222-2222-222222222222}"));
        Assert.False(AudioRoleDefaults.IsWasapiEndpointId(@"\\?\SWD#MMDEVAPI#{0.0.1.00000000}.{abc}#iface"));
        Assert.False(AudioRoleDefaults.IsWasapiEndpointId("mock-input-default"));
        Assert.False(AudioRoleDefaults.IsWasapiEndpointId(null));

        // ActiveAecMode resolution and truthful readouts.
        Assert.Equal(ActiveAecMode.None, AudioRoleDefaults.ResolveActiveAecMode(false, false));
        Assert.Equal(ActiveAecMode.None, AudioRoleDefaults.ResolveActiveAecMode(false, true));
        Assert.Equal(ActiveAecMode.SoftwareAec3, AudioRoleDefaults.ResolveActiveAecMode(true, false));
        Assert.Equal(ActiveAecMode.Hardware, AudioRoleDefaults.ResolveActiveAecMode(true, true));

        var softwareActive = new AudioRoleStatus(
            AudioRole.NonDuckingMedia,
            "wasapi_endpoint_pinned",
            LinuxPreAdmEnvApplied: false,
            WindowsEndpointPinned: true,
            ActiveAecMode.SoftwareAec3,
            EffectiveEchoCancellation: true);
        Assert.Equal("None — bypassed in Hi-Res Audio",
            AudioRoleDefaults.FormatActiveAecReadout(softwareActive, hiResAudioEnabled: true, isConnected: true));
        Assert.Equal("Software AEC3 (non-ducking)",
            AudioRoleDefaults.FormatActiveAecReadout(softwareActive, hiResAudioEnabled: false, isConnected: true));
        Assert.Equal("eConsole endpoint pinned", AudioRoleDefaults.FormatEndpointPinBadge(softwareActive));

        var disabledEc = softwareActive with { EffectiveEchoCancellation = false };
        Assert.DoesNotContain("Software AEC3",
            AudioRoleDefaults.FormatActiveAecReadout(disabledEc, hiResAudioEnabled: false, isConnected: true));

        var hardwareActive = softwareActive with { ActiveAecMode = ActiveAecMode.Hardware };
        Assert.Equal("Hardware",
            AudioRoleDefaults.FormatActiveAecReadout(hardwareActive, hiResAudioEnabled: false, isConnected: true));

        var commsUnpinned = new AudioRoleStatus(
            AudioRole.SystemCallMode,
            "system_call_mode",
            LinuxPreAdmEnvApplied: false,
            WindowsEndpointPinned: false,
            ActiveAecMode.None,
            EffectiveEchoCancellation: true);
        Assert.Equal("OS Communications role", AudioRoleDefaults.FormatEndpointPinBadge(commsUnpinned));
        Assert.Contains("may duck",
            AudioRoleDefaults.FormatActiveAecReadout(commsUnpinned, hiResAudioEnabled: false, isConnected: false),
            StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void AudioRoleStatus_TryParseJson_ParsesRedactedPayloadAndHandlesInvalidInput()
    {
        const string json = """
            {
              "audio_role": "non_ducking_media",
              "applied_mechanism": "wasapi_endpoint_pinned",
              "linux_pre_adm_env_applied": false,
              "windows_endpoint_pinned": true,
              "active_aec_mode": "software_aec3",
              "effective_echo_cancellation": true
            }
            """;

        Assert.True(AudioRoleStatus.TryParseJson(json, out AudioRoleStatus? status));
        Assert.NotNull(status);
        Assert.Equal(AudioRole.NonDuckingMedia, status!.AudioRole);
        Assert.Equal("wasapi_endpoint_pinned", status.AppliedMechanism);
        Assert.False(status.LinuxPreAdmEnvApplied);
        Assert.True(status.WindowsEndpointPinned);
        Assert.Equal(ActiveAecMode.SoftwareAec3, status.ActiveAecMode);
        Assert.True(status.EffectiveEchoCancellation);

        Assert.True(AudioRoleStatus.TryParseJson("""{"audio_role":"system_call_mode","active_aec_mode":"hardware","effective_echo_cancellation":false}""", out AudioRoleStatus? sys));
        Assert.Equal(AudioRole.SystemCallMode, sys!.AudioRole);
        Assert.Equal(ActiveAecMode.Hardware, sys.ActiveAecMode);
        Assert.False(sys.EffectiveEchoCancellation);

        Assert.False(AudioRoleStatus.TryParseJson(null, out _));
        Assert.False(AudioRoleStatus.TryParseJson("", out _));
        Assert.False(AudioRoleStatus.TryParseJson("{invalid", out _));
        Assert.False(AudioRoleStatus.TryParseJson("[]", out _));
    }

    [Fact]
    public async Task SessionStore_NonDuckingMedia_PinsEConsoleEndpointAndPersistsRoleAcrossRestart()
    {
        const string eConsoleMic = "{0.0.1.00000000}.{11111111-1111-1111-1111-111111111111}";
        const string commsMic = "{0.0.1.00000000}.{22222222-2222-2222-2222-222222222222}";
        const string eConsoleSpk = "{0.0.0.00000000}.{33333333-3333-3333-3333-333333333333}";
        const string commsSpk = "{0.0.0.00000000}.{44444444-4444-4444-4444-444444444444}";

        var roleEvents = new List<AudioRole>();
        var transport = new MockVoiceTransport();
        transport.SetAvailableAudioDevices(
            inputs:
            [
                new AudioDeviceInfo(eConsoleMic, "Desk Mic (eConsole)", "input", 0, IsDefault: true),
                new AudioDeviceInfo(commsMic, "Headset HFP (Comms)", "input", 1, IsDefault: false),
            ],
            outputs:
            [
                new AudioDeviceInfo(eConsoleSpk, "Speakers (eConsole)", "output", 0, IsDefault: true),
                new AudioDeviceInfo(commsSpk, "Headset Hands-Free (Comms)", "output", 1, IsDefault: false),
            ]);

        var enumerator = new RoleAwareStubEnumerator(
            eConsoleMic,
            commsMic,
            eConsoleSpk,
            commsSpk,
            onRoleChanged: roleEvents.Add);
        var prefStore = new StubAudioDevicePreferenceStore();

        using (var session = new MumboSessionStore(
            transport,
            new StubBookmarkStore(),
            audioDevicePreferenceStore: prefStore,
            audioDeviceEnumerator: enumerator))
        {
            await session.RestoreAudioDevicePreferencesAsync();

            // Default is NonDuckingMedia and concrete eConsole endpoints are pinned while picker remains System Default.
            Assert.Equal(AudioRole.NonDuckingMedia, session.AudioRole);
            Assert.Null(session.SelectedInputDeviceId);
            Assert.Null(session.SelectedOutputDeviceId);
            Assert.Equal(eConsoleMic, transport.SelectedInputDeviceId);
            Assert.Equal(eConsoleSpk, transport.SelectedOutputDeviceId);
            Assert.True(session.AudioRoleStatus.WindowsEndpointPinned);
            Assert.Equal("wasapi_endpoint_pinned", session.AudioRoleStatus.AppliedMechanism);

            // Refresh must not overwrite SelectedInputDeviceId from null to the pinned GUID.
            await session.RefreshAudioDevicesAsync();
            Assert.Null(session.SelectedInputDeviceId);
            Assert.Null(session.SelectedOutputDeviceId);

            // Connect + Hi-Res toggles truthful ActiveAecMode to None.
            await transport.ConnectAsync(new JoinTokenResponse(
                "wss://livekit.example.com", "tok", "ch-1", "mumbo-ch-1", "alice", "Alice", "2030-01-01T00:00:00Z"));
            Assert.Equal(ActiveAecMode.SoftwareAec3, session.ActiveAecMode);

            await session.SetHiResAudioEnabledAsync(true);
            Assert.Equal(ActiveAecMode.None, session.ActiveAecMode);
            Assert.False(session.AudioRoleStatus.EffectiveEchoCancellation);

            await session.SetHiResAudioEnabledAsync(false);
            Assert.Equal(ActiveAecMode.SoftwareAec3, session.ActiveAecMode);

            // Switching to SystemCallMode persists role, updates enumerator, and clears default pin.
            await session.SetAudioRoleAsync(AudioRole.SystemCallMode);
            Assert.Equal(AudioRole.SystemCallMode, session.AudioRole);
            Assert.Equal("system_call_mode", prefStore.Saved?.AudioRole);
            Assert.Null(transport.SelectedInputDeviceId);
            Assert.Null(transport.SelectedOutputDeviceId);
            Assert.False(session.AudioRoleStatus.WindowsEndpointPinned);
            Assert.Contains(AudioRole.SystemCallMode, roleEvents);
        }

        // Restart restores SystemCallMode without re-pinning eConsole.
        var restartTransport = new MockVoiceTransport();
        var restartEnumerator = new RoleAwareStubEnumerator(eConsoleMic, commsMic, eConsoleSpk, commsSpk);
        using (var restored = new MumboSessionStore(
            restartTransport,
            new StubBookmarkStore(),
            audioDevicePreferenceStore: prefStore,
            audioDeviceEnumerator: restartEnumerator))
        {
            await restored.RestoreAudioDevicePreferencesAsync();
            Assert.Equal(AudioRole.SystemCallMode, restored.AudioRole);
            Assert.Equal(AudioRole.SystemCallMode, restartEnumerator.PreferredRole);
            Assert.Null(restartTransport.SelectedInputDeviceId);
            Assert.Null(restartTransport.SelectedOutputDeviceId);
        }

        // Transport failure during SetAudioRoleAsync rolls back enumerator preferred role.
        var failingTransport = new FailingAudioRoleTransport();
        var rollbackEnumerator = new RoleAwareStubEnumerator(eConsoleMic, commsMic, eConsoleSpk, commsSpk);
        using (var rollbackSession = new MumboSessionStore(
            failingTransport,
            new StubBookmarkStore(),
            audioDeviceEnumerator: rollbackEnumerator))
        {
            Assert.Equal(AudioRole.NonDuckingMedia, rollbackEnumerator.PreferredRole);
            await Assert.ThrowsAsync<InvalidOperationException>(
                () => rollbackSession.SetAudioRoleAsync(AudioRole.SystemCallMode));
            Assert.Equal(AudioRole.NonDuckingMedia, rollbackEnumerator.PreferredRole);
            Assert.Equal(AudioRole.NonDuckingMedia, rollbackSession.AudioRole);
        }
    }

    [Fact]
    public async Task NativeVoiceTransport_AudioRole_OffloadsErrorsRollingUpgradesAndStateJson()
    {
        int callerThreadId = -1;
        int setRoleThreadId = -1;
        bool failRole = false;
        bool throwEntryPoint = false;
        string? lastConnectJson = null;
        string statusJson = """
            {
              "audio_role": "non_ducking_media",
              "applied_mechanism": "wasapi_endpoint_pinned",
              "linux_pre_adm_env_applied": false,
              "windows_endpoint_pinned": true,
              "active_aec_mode": "software_aec3",
              "effective_echo_cancellation": true
            }
            """;
        string stateJson = """
            {
              "state": "Connected",
              "channel_id": "ch-1",
              "room_name": "mumbo-ch-1",
              "identity": "alice",
              "audio_role": "non_ducking_media",
              "active_aec_mode": "software_aec3",
              "last_error": "unsupported audio_role"
            }
            """;

        using var transport = new NativeVoiceTransport(
            new nint(424242),
            connectNative: (_, json) =>
            {
                lastConnectJson = json;
                return 0;
            },
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            stateJsonProvider: () => stateJson,
            setAudioRoleNative: (_, role) =>
            {
                setRoleThreadId = Environment.CurrentManagedThreadId;
                if (throwEntryPoint)
                {
                    throw new EntryPointNotFoundException("mumbo_voice_set_audio_role");
                }

                if (failRole)
                {
                    return -6;
                }

                statusJson = role == "system_call_mode"
                    ? """{"audio_role":"system_call_mode","applied_mechanism":"system_call_mode","linux_pre_adm_env_applied":false,"windows_endpoint_pinned":false,"active_aec_mode":"software_aec3","effective_echo_cancellation":true}"""
                    : """{"audio_role":"non_ducking_media","applied_mechanism":"wasapi_endpoint_pinned","linux_pre_adm_env_applied":false,"windows_endpoint_pinned":true,"active_aec_mode":"software_aec3","effective_echo_cancellation":true}""";
                return 0;
            },
            audioRoleStatusJsonNative: _ => throwEntryPoint
                ? throw new EntryPointNotFoundException("mumbo_voice_audio_role_status_json")
                : statusJson);

        Assert.True(transport.SyncFromNativeState());
        Assert.Equal(AudioRole.NonDuckingMedia, transport.AudioRole);
        Assert.Equal(ActiveAecMode.SoftwareAec3, transport.AudioRoleStatus.ActiveAecMode);
        Assert.True(transport.AudioRoleStatus.WindowsEndpointPinned);

        await RunOnDedicatedThreadAsync(() =>
        {
            callerThreadId = Environment.CurrentManagedThreadId;
            transport.SetAudioRoleAsync(AudioRole.SystemCallMode).GetAwaiter().GetResult();
        });
        Assert.NotEqual(callerThreadId, setRoleThreadId);
        Assert.Equal(AudioRole.SystemCallMode, transport.AudioRole);
        Assert.False(transport.AudioRoleStatus.WindowsEndpointPinned);

        // Stale snapshot claiming non_ducking_media must not revert explicit local override.
        stateJson = """
            {
              "state": "Connected",
              "channel_id": "ch-1",
              "room_name": "mumbo-ch-1",
              "identity": "alice",
              "audio_role": "non_ducking_media",
              "active_aec_mode": "software_aec3",
              "last_error": "unsupported audio_role"
            }
            """;
        transport.SyncFromNativeState();
        Assert.Equal(AudioRole.SystemCallMode, transport.AudioRole);

        // Connect payload carries audio_role.
        await transport.ConnectAsync(new JoinTokenResponse(
            "wss://livekit.example.com", "tok", "ch-1", "mumbo-ch-1", "alice", "Alice", "2030-01-01T00:00:00Z"));
        using (JsonDocument doc = JsonDocument.Parse(lastConnectJson!))
        {
            Assert.Equal("system_call_mode", doc.RootElement.GetProperty("options").GetProperty("audio_role").GetString());
        }

        // Native error surfaces sanitized last_error.
        failRole = true;
        InvalidOperationException err = await Assert.ThrowsAsync<InvalidOperationException>(
            () => transport.SetAudioRoleAsync(AudioRole.NonDuckingMedia));
        Assert.Contains("unsupported audio_role", err.Message);
        failRole = false;

        // Rolling upgrade: EntryPointNotFoundException degrades cleanly without crashing.
        throwEntryPoint = true;
        await transport.SetAudioRoleAsync(AudioRole.NonDuckingMedia);
        Assert.Equal(AudioRole.NonDuckingMedia, transport.AudioRole);
    }

    private sealed class FailingAudioRoleTransport : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState => VoiceConnectionState.Disconnected;
        public string? ActiveChannelId => null;
        public string? ActiveRoomName => null;
        public bool IsMuted => false;
        public bool IsDeafened => false;
        public bool IsTransmitting => false;
        public IReadOnlyList<ParticipantState> Participants => [];
        public event EventHandler? StateChanged { add { } remove { } }
        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task DisconnectAsync(CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetAudioRoleAsync(AudioRole role, CancellationToken cancellationToken = default) =>
            throw new InvalidOperationException("role switch failed");
    }

    private sealed class RoleAwareStubEnumerator(
        string eConsoleMic,
        string commsMic,
        string eConsoleSpk,
        string commsSpk,
        Action<AudioRole>? onRoleChanged = null) : IAudioDeviceEnumerator
    {
        public AudioRole PreferredRole { get; private set; } = AudioRole.NonDuckingMedia;

        public event EventHandler? DevicesChanged
        {
            add { }
            remove { }
        }

        public void SetPreferredAudioRole(AudioRole role)
        {
            PreferredRole = role;
            onRoleChanged?.Invoke(role);
        }

        public string? ResolveDefaultInputDeviceId(AudioRole role) =>
            role == AudioRole.SystemCallMode ? commsMic : eConsoleMic;

        public string? ResolveDefaultOutputDeviceId(AudioRole role) =>
            role == AudioRole.SystemCallMode ? commsSpk : eConsoleSpk;

        public Task<AudioDeviceList> EnumerateDevicesAsync(CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            string defaultMic = PreferredRole == AudioRole.SystemCallMode ? commsMic : eConsoleMic;
            string defaultSpk = PreferredRole == AudioRole.SystemCallMode ? commsSpk : eConsoleSpk;
            return Task.FromResult(new AudioDeviceList(
                Inputs:
                [
                    new AudioDeviceInfo(eConsoleMic, "Desk Mic", "input", 0, IsDefault: defaultMic == eConsoleMic),
                    new AudioDeviceInfo(commsMic, "Headset HFP", "input", 1, IsDefault: defaultMic == commsMic),
                ],
                Outputs:
                [
                    new AudioDeviceInfo(eConsoleSpk, "Speakers", "output", 0, IsDefault: defaultSpk == eConsoleSpk),
                    new AudioDeviceInfo(commsSpk, "Hands-Free", "output", 1, IsDefault: defaultSpk == commsSpk),
                ]));
        }
    }

    private static Task RunOnDedicatedThreadAsync(Action action)
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                action();
                tcs.SetResult();
            }
            catch (Exception ex)
            {
                tcs.SetException(ex);
            }
        })
        {
            IsBackground = true,
            Name = "AudioDeviceTests-CallerThread",
        };
        thread.Start();
        return tcs.Task;
    }

    private sealed class RecordingVoiceTransport(
        Func<AudioDeviceList> listHandler,
        Action<string?>? setInputHandler = null,
        Action<string?>? setOutputHandler = null) : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState => VoiceConnectionState.Disconnected;

        public string? ActiveChannelId => null;

        public string? ActiveRoomName => null;

        public bool IsMuted => false;

        public bool IsDeafened => false;

        public bool IsTransmitting => false;

        public string? SelectedInputDeviceId { get; private set; }

        public string? SelectedOutputDeviceId { get; private set; }

        public IReadOnlyList<ParticipantState> Participants => [];

        public event EventHandler? StateChanged
        {
            add { }
            remove { }
        }

        public AudioDeviceList ListAudioDevices() => listHandler();

        public Task SetInputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            setInputHandler?.Invoke(deviceId);
            SelectedInputDeviceId = deviceId;
            return Task.CompletedTask;
        }

        public Task SetOutputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            setOutputHandler?.Invoke(deviceId);
            SelectedOutputDeviceId = deviceId;
            return Task.CompletedTask;
        }

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default) =>
            Task.CompletedTask;

        public Task DisconnectAsync(CancellationToken cancellationToken = default) =>
            Task.CompletedTask;

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) =>
            Task.CompletedTask;

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) =>
            Task.CompletedTask;

        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) =>
            Task.CompletedTask;
    }

    private sealed class StubAudioDeviceEnumerator : IAudioDeviceEnumerator
    {
        private readonly Func<AudioDeviceList>? _enumerateHandler;
        private AudioDeviceList _devices;
        private int _enumerateCalls;

        public StubAudioDeviceEnumerator(AudioDeviceList initialDevices)
        {
            _devices = initialDevices;
        }

        public StubAudioDeviceEnumerator(Func<AudioDeviceList> enumerateHandler)
        {
            _devices = AudioDeviceList.Empty;
            _enumerateHandler = enumerateHandler;
        }

        public int EnumerateCalls => Volatile.Read(ref _enumerateCalls);

        public event EventHandler? DevicesChanged;

        public void SetDevices(AudioDeviceList devices) => _devices = devices;

        public void RaiseDevicesChanged() => DevicesChanged?.Invoke(this, EventArgs.Empty);

        public Task<AudioDeviceList> EnumerateDevicesAsync(CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            Interlocked.Increment(ref _enumerateCalls);
            AudioDeviceList result = _enumerateHandler is not null ? _enumerateHandler() : _devices;
            return Task.FromResult(result);
        }
    }

    private sealed class StubBookmarkStore : IBookmarkStore
    {
        private List<ServerBookmark> _items = [];

        public IReadOnlyList<ServerBookmark> Load() => _items.AsReadOnly();

        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => _items = [.. bookmarks];
    }

    private sealed class StubAudioDevicePreferenceStore : IAudioDevicePreferenceStore
    {
        public StubAudioDevicePreferenceStore(AudioDevicePreferences? initial = null)
        {
            Saved = initial;
        }

        public AudioDevicePreferences? Saved { get; private set; }

        public AudioDevicePreferences Load() => Saved ?? new AudioDevicePreferences();

        public void Save(AudioDevicePreferences preferences) => Saved = preferences;
    }
}
