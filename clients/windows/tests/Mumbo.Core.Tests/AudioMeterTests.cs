using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AudioMeterTests
{
    [Fact]
    public void ClampLevel_SanitizesOutOfRangeAndNonFiniteValues()
    {
        Assert.Equal(0f, AudioMeterModel.ClampLevel(-0.5f));
        Assert.Equal(0f, AudioMeterModel.ClampLevel(0f));
        Assert.Equal(0.42f, AudioMeterModel.ClampLevel(0.42f), precision: 4);
        Assert.Equal(1f, AudioMeterModel.ClampLevel(1f));
        Assert.Equal(1f, AudioMeterModel.ClampLevel(2.75f));
        Assert.Equal(0f, AudioMeterModel.ClampLevel(float.NaN));
        Assert.Equal(0f, AudioMeterModel.ClampLevel(float.PositiveInfinity));
        Assert.Equal(0f, AudioMeterModel.ClampLevel(float.NegativeInfinity));
    }

    [Fact]
    public void DecibelsToNormalized_ReplicatesNeoMumbleNinetySixDbFloor()
    {
        Assert.Equal(0f, AudioMeterModel.DecibelsToNormalized(-96f), precision: 4);
        Assert.Equal(0f, AudioMeterModel.DecibelsToNormalized(-120f), precision: 4);
        Assert.Equal(0.5f, AudioMeterModel.DecibelsToNormalized(-48f), precision: 4);
        Assert.Equal(1f, AudioMeterModel.DecibelsToNormalized(0f), precision: 4);
        Assert.Equal(1f, AudioMeterModel.DecibelsToNormalized(6f), precision: 4);
        Assert.Equal(0f, AudioMeterModel.DecibelsToNormalized(float.NaN));
        Assert.Equal(0f, AudioMeterModel.DecibelsToNormalized(-20f, floorDb: 0f));
    }

    [Fact]
    public void StandardizedLogDbfsScale_MapsMinusSixtyToZeroAndFormatsLabels()
    {
        Assert.Equal(-60.0f, AudioMeterModel.MeterFloorDbfs, precision: 4);
        Assert.Equal(0.0f, AudioMeterModel.MeterCeilingDbfs, precision: 4);

        Assert.Equal(-60.0f, AudioMeterModel.NormalizedToDbfs(0f), precision: 4);
        Assert.Equal(-45.0f, AudioMeterModel.NormalizedToDbfs(0.25f), precision: 4);
        Assert.Equal(-30.0f, AudioMeterModel.NormalizedToDbfs(0.50f), precision: 4);
        Assert.Equal(0.0f, AudioMeterModel.NormalizedToDbfs(1f), precision: 4);
        Assert.Equal(-60.0f, AudioMeterModel.NormalizedToDbfs(float.NaN), precision: 4);

        Assert.Equal(0f, AudioMeterModel.DbfsToNormalized(-60f), precision: 4);
        Assert.Equal(0.25f, AudioMeterModel.DbfsToNormalized(-45f), precision: 4);
        Assert.Equal(0.50f, AudioMeterModel.DbfsToNormalized(-30f), precision: 4);
        Assert.Equal(1f, AudioMeterModel.DbfsToNormalized(0f), precision: 4);
        Assert.Equal(1f, AudioMeterModel.DbfsToNormalized(6f), precision: 4);
        Assert.Equal(0f, AudioMeterModel.DbfsToNormalized(-90f), precision: 4);
        Assert.Equal(0f, AudioMeterModel.DbfsToNormalized(float.NaN), precision: 4);

        Assert.Equal(0f, AudioMeterModel.AmplitudeToNormalizedDbfs(0f), precision: 4);
        Assert.Equal(0f, AudioMeterModel.AmplitudeToNormalizedDbfs(-0.5f), precision: 4);
        Assert.Equal(0f, AudioMeterModel.AmplitudeToNormalizedDbfs(float.NaN), precision: 4);
        Assert.Equal(0f, AudioMeterModel.AmplitudeToNormalizedDbfs(0.001f), precision: 3); // -60 dBFS
        Assert.InRange(AudioMeterModel.AmplitudeToNormalizedDbfs(0.1f), 0.66f, 0.67f); // -20 dBFS -> 40/60
        Assert.Equal(1f, AudioMeterModel.AmplitudeToNormalizedDbfs(1f), precision: 4);

        Assert.Equal("-60 dBFS", AudioMeterModel.FormatDbfs(0f));
        Assert.Equal("-\u221E dBFS", AudioMeterModel.FormatDbfs(0f, showInfinityAtFloor: true));
        Assert.Equal("-45 dBFS", AudioMeterModel.FormatDbfs(0.25f));
        Assert.Equal("-30 dBFS", AudioMeterModel.FormatDbfs(0.50f));
        Assert.Equal("0 dBFS", AudioMeterModel.FormatDbfs(1f));

        Assert.Equal(0.25f, VadMeterZones.DefaultLowerThreshold, precision: 4);
        Assert.Equal(0.50f, VadMeterZones.DefaultUpperThreshold, precision: 4);

        Assert.Equal(1f, AudioMeterModel.DisplayMeterLevel(0.1f, 1.0f), precision: 4);
        Assert.Equal(0f, AudioMeterModel.DisplayMeterLevel(0f, float.NaN), precision: 4);
    }

    [Fact]
    public void ComputeRmsAndPeak_HandlesEmptySilenceSignalAndNonFiniteSamples()
    {
        Assert.Equal(0f, AudioMeterModel.ComputeRms(ReadOnlySpan<float>.Empty));
        Assert.Equal(0f, AudioMeterModel.ComputePeak(ReadOnlySpan<float>.Empty));

        float[] constantHalf = [0.5f, -0.5f, 0.5f, -0.5f];
        Assert.Equal(0.5f, AudioMeterModel.ComputeRms(constantHalf), precision: 4);
        Assert.Equal(0.5f, AudioMeterModel.ComputePeak(constantHalf), precision: 4);

        float[] noisy = [float.NaN, 1.8f, float.PositiveInfinity, -0.25f];
        Assert.Equal(1f, AudioMeterModel.ComputePeak(noisy), precision: 4);
        float expectedRms = MathF.Sqrt((1.0f + 0.0625f) / 4f);
        Assert.Equal(expectedRms, AudioMeterModel.ComputeRms(noisy), precision: 4);
    }

    [Fact]
    public void Constructor_ValidatesTimeConstantsAndNormalizesThresholds()
    {
        Assert.Throws<ArgumentOutOfRangeException>(() => new AudioMeterModel(attackTauMs: -1f));
        Assert.Throws<ArgumentOutOfRangeException>(() => new AudioMeterModel(attackTauMs: float.NaN));
        Assert.Throws<ArgumentOutOfRangeException>(() => new AudioMeterModel(releaseTauMs: -1f));
        Assert.Throws<ArgumentOutOfRangeException>(() => new AudioMeterModel(peakHoldMs: -10.0));
        Assert.Throws<ArgumentOutOfRangeException>(() => new AudioMeterModel(peakDecayPerSecond: -0.1f));

        var meter = new AudioMeterModel(lowerThreshold: 0.6f, upperThreshold: 0.5f);
        Assert.Equal(0.6f, meter.LowerThreshold, precision: 4);
        Assert.Equal(0.6f + VadMeterZones.MinThresholdGap, meter.UpperThreshold, precision: 4);
    }

    [Fact]
    public void Update_AttackRisesFasterThanReleaseFallsAndSnapsToSilenceFloor()
    {
        var meter = new AudioMeterModel(
            attackTauMs: 25f,
            releaseTauMs: 180f,
            peakHoldMs: 500.0,
            peakDecayPerSecond: 0.5f);

        // Single 25ms frame toward 1.0 should jump ~63.2% (1 - e^-1)
        AudioMeterSnapshot attackSnap = meter.Update(1.0f, deltaMs: 25.0);
        Assert.InRange(attackSnap.Level, 0.60f, 0.66f);

        // Settle near 1.0
        for (int i = 0; i < 20; i++)
        {
            meter.Update(1.0f, deltaMs: 25.0);
        }
        float highLevel = meter.Level;
        Assert.InRange(highLevel, 0.99f, 1.0f);

        // Single 25ms release frame toward 0.0 should drop much less than attack rose
        AudioMeterSnapshot releaseSnap = meter.Update(0.0f, deltaMs: 25.0);
        float drop = highLevel - releaseSnap.Level;
        Assert.InRange(drop, 0.05f, 0.20f);
        Assert.True(attackSnap.Level > drop, "Attack must respond faster than release.");

        // Prolonged silence snaps cleanly to exact 0
        for (int i = 0; i < 120; i++)
        {
            meter.Update(0.0f, deltaMs: 25.0);
        }
        Assert.Equal(0f, meter.Level);
        Assert.Equal(0f, meter.PeakLevel);
    }

    [Fact]
    public void Update_IgnoresZeroOrNonFiniteDeltaMsWithoutCorruptingState()
    {
        var meter = new AudioMeterModel(attackTauMs: 25f, releaseTauMs: 180f);
        meter.Update(0.8f, deltaMs: 50.0);
        float before = meter.Level;

        meter.Update(0.0f, deltaMs: 0.0);
        meter.Update(0.0f, deltaMs: -15.0);
        meter.Update(0.0f, deltaMs: double.NaN);

        Assert.Equal(before, meter.Level);
    }

    [Fact]
    public void PeakHoldAndDecay_HoldsDuringWindowThenDecaysLinearly()
    {
        var meter = new AudioMeterModel(
            attackTauMs: 0f,
            releaseTauMs: 0f,
            peakHoldMs: 500.0,
            peakDecayPerSecond: 0.5f);

        // Spike to 0.8
        AudioMeterSnapshot spike = meter.Update(0.8f, deltaMs: 16.0);
        Assert.Equal(0.8f, spike.Level, precision: 4);
        Assert.Equal(0.8f, spike.PeakLevel, precision: 4);

        // Drop signal to 0 for 300ms (still inside 500ms hold window)
        AudioMeterSnapshot held = meter.Update(0.0f, deltaMs: 300.0);
        Assert.Equal(0f, held.Level, precision: 4);
        Assert.Equal(0.8f, held.PeakLevel, precision: 4);

        // Advance another 400ms -> 200ms remaining hold + 200ms decay at 0.5/s = -0.10
        AudioMeterSnapshot decaying = meter.Update(0.0f, deltaMs: 400.0);
        Assert.Equal(0.7f, decaying.PeakLevel, precision: 3);

        // A new higher spike resets peak and hold window
        AudioMeterSnapshot secondSpike = meter.Update(0.9f, deltaMs: 16.0);
        Assert.Equal(0.9f, secondSpike.PeakLevel, precision: 4);

        AudioMeterSnapshot heldAgain = meter.Update(0.2f, deltaMs: 400.0);
        Assert.Equal(0.9f, heldAgain.PeakLevel, precision: 4);

        // Decay never falls below current Level (0.2)
        AudioMeterSnapshot floorClamped = meter.Update(0.2f, deltaMs: 5000.0);
        Assert.Equal(0.2f, floorClamped.PeakLevel, precision: 4);
    }

    [Fact]
    public void VadHysteresisHelpers_OpenAtUpperAndCloseBelowLower()
    {
        var meter = new AudioMeterModel(
            lowerThreshold: 0.20f,
            upperThreshold: 0.50f,
            attackTauMs: 0f,
            releaseTauMs: 0f);

        bool gateOpen = false;

        // Below lower threshold
        meter.Update(0.10f, deltaMs: 16.0);
        Assert.False(meter.IsAboveCloseThreshold);
        Assert.False(meter.IsAboveOpenThreshold);
        Assert.Equal(AudioMeterZone.BelowLower, meter.ActiveZone);
        gateOpen = meter.EvaluateVadGate(gateOpen);
        Assert.False(gateOpen);

        // Rising into hold zone [0.20, 0.50) does NOT open closed gate
        meter.Update(0.35f, deltaMs: 16.0);
        Assert.True(meter.IsAboveCloseThreshold);
        Assert.False(meter.IsAboveOpenThreshold);
        Assert.Equal(AudioMeterZone.Hold, meter.ActiveZone);
        gateOpen = meter.EvaluateVadGate(gateOpen);
        Assert.False(gateOpen);

        // Crossing upper threshold opens gate
        meter.Update(0.55f, deltaMs: 16.0);
        Assert.True(meter.IsAboveCloseThreshold);
        Assert.True(meter.IsAboveOpenThreshold);
        Assert.Equal(AudioMeterZone.Speaking, meter.ActiveZone);
        gateOpen = meter.EvaluateVadGate(gateOpen);
        Assert.True(gateOpen);

        // Falling back into hold zone [0.20, 0.50) keeps gate OPEN (hysteresis)
        meter.Update(0.30f, deltaMs: 16.0);
        Assert.True(meter.IsAboveCloseThreshold);
        Assert.False(meter.IsAboveOpenThreshold);
        Assert.Equal(AudioMeterZone.Hold, meter.ActiveZone);
        gateOpen = meter.EvaluateVadGate(gateOpen);
        Assert.True(gateOpen);

        // Falling below lower threshold closes gate
        meter.Update(0.15f, deltaMs: 16.0);
        Assert.False(meter.IsAboveCloseThreshold);
        Assert.False(meter.IsAboveOpenThreshold);
        Assert.Equal(AudioMeterZone.BelowLower, meter.ActiveZone);
        gateOpen = meter.EvaluateVadGate(gateOpen);
        Assert.False(gateOpen);
    }

    [Fact]
    public void SuppressedUpdate_ForcesZeroLevelAndMutedZone()
    {
        var meter = new AudioMeterModel(
            lowerThreshold: 0.10f,
            upperThreshold: 0.30f,
            attackTauMs: 0f,
            releaseTauMs: 0f);

        meter.Update(0.75f, deltaMs: 16.0);
        Assert.Equal(AudioMeterZone.Speaking, meter.ActiveZone);

        AudioMeterSnapshot muted = meter.Update(0.90f, deltaMs: 16.0, suppressed: true);
        Assert.True(muted.IsSuppressed);
        Assert.Equal(0f, muted.Level);
        Assert.Equal(0f, muted.PeakLevel);
        Assert.Equal(0, muted.Percentage);
        Assert.Equal(AudioMeterZone.Muted, muted.ActiveZone);
        Assert.False(muted.IsAboveOpenThreshold);
        Assert.False(muted.IsAboveCloseThreshold);
        Assert.False(meter.EvaluateVadGate(currentlyOpen: true));
    }

    [Fact]
    public void ResetAndComputeZones_ClearsDynamicStateWhilePreservingThresholds()
    {
        var meter = new AudioMeterModel(
            lowerThreshold: 0.15f,
            upperThreshold: 0.45f,
            attackTauMs: 0f,
            releaseTauMs: 0f);

        meter.UpdateFromPcm([0.5f, -0.5f, 0.5f, -0.5f], deltaMs: 16.0);
        Assert.Equal(0.5f, meter.Level, precision: 4);
        Assert.Equal(0.5f, meter.PeakLevel, precision: 4);

        VadMeterZones zones = meter.ComputeZones(totalWidth: 200.0);
        Assert.Equal(30.0, zones.LowerX, precision: 3);
        Assert.Equal(90.0, zones.UpperX, precision: 3);
        Assert.Equal(100.0, zones.LevelX, precision: 3);
        Assert.Equal(50, zones.Percentage);

        meter.Reset();
        Assert.Equal(0f, meter.Level);
        Assert.Equal(0f, meter.PeakLevel);
        Assert.False(meter.IsSuppressed);
        Assert.Equal(AudioMeterZone.BelowLower, meter.ActiveZone);
        Assert.Equal(0.15f, meter.LowerThreshold, precision: 4);
        Assert.Equal(0.45f, meter.UpperThreshold, precision: 4);
    }

    [Fact]
    public void Update_ContinuousDecayAcrossTimerTicksWithoutNewInputSamples()
    {
        var meter = new AudioMeterModel(
            attackTauMs: 25f,
            releaseTauMs: 180f,
            peakHoldMs: 650.0,
            peakDecayPerSecond: 0.65f);

        meter.Update(0.9f, deltaMs: 100.0);
        float peakAfterSpeech = meter.Level;
        Assert.True(peakAfterSpeech > 0.8f);

        float previous = peakAfterSpeech;
        int monotonicDrops = 0;
        for (int tick = 0; tick < 30; tick++)
        {
            AudioMeterSnapshot snap = meter.Update(0f, deltaMs: AudioMeterModel.RefreshIntervalMs);
            Assert.True(snap.Level <= previous, $"Expected smooth release decay at tick {tick}.");
            if (snap.Level < previous)
            {
                monotonicDrops++;
            }

            previous = snap.Level;
        }

        Assert.True(monotonicDrops >= 20, "Meter should decay smoothly across consecutive timer ticks.");
        Assert.InRange(meter.Level, 0.01f, 0.25f);
        Assert.Equal(peakAfterSpeech, meter.PeakLevel, precision: 4);

        // Advance past peak hold window (650ms) and confirm peak tick decays monotonically.
        float peakBeforeDecay = meter.PeakLevel;
        for (int tick = 0; tick < 30; tick++)
        {
            meter.Update(0f, deltaMs: AudioMeterModel.RefreshIntervalMs);
        }

        Assert.True(meter.PeakLevel < peakBeforeDecay, "Peak hold tick should decay after hold window elapses.");
    }

    [Fact]
    public async Task SessionStore_LevelOnlyTransportUpdate_OnlyRaisesLocalAudioLevel()
    {
        int pollCalls = 0;
        string currentLevelJson = "0.25";
        string BuildSnapshot()
        {
            int count = Interlocked.Increment(ref pollCalls);
            string level = count <= 2 ? "0.25" : currentLevelJson;
            return $$"""
            {
              "state": "Connected",
              "room_name": "mumbo-root",
              "channel_id": "root",
              "identity": "alice",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "local_audio_level": {{level}},
              "participants": [
                {
                  "identity": "alice",
                  "display_name": "Alice",
                  "is_speaking": true,
                  "is_muted": false,
                  "is_deafened": false,
                  "audio_level": {{level}}
                }
              ]
            }
            """;
        }

        using var transport = new NativeVoiceTransport(
            stateJsonProvider: BuildSnapshot,
            pollInterval: TimeSpan.FromMilliseconds(15));
        using var session = new MumboSessionStore(transport);

        var token = new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "tok",
            ChannelId: "root",
            RoomName: "mumbo-root",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2099-01-01T00:00:00Z");
        await transport.ConnectAsync(token);

        var changedProperties = new System.Collections.Concurrent.ConcurrentQueue<string?>();
        session.PropertyChanged += (_, e) => changedProperties.Enqueue(e.PropertyName);

        currentLevelJson = "0.72";
        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (sw.Elapsed < TimeSpan.FromSeconds(2)
            && !changedProperties.Contains(nameof(MumboSessionStore.LocalAudioLevel)))
        {
            await Task.Delay(10);
        }

        string?[] observed = changedProperties.ToArray();
        Assert.NotEmpty(observed);
        Assert.All(
            observed,
            prop => Assert.Equal(nameof(MumboSessionStore.LocalAudioLevel), prop));
        Assert.InRange(session.LocalAudioLevel, 0.70f, 0.74f);
    }
}
