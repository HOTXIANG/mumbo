using System.Text.Json;
using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AudioPluginRackTests
{
    [Fact]
    public void BuiltInPresets_ExistAndContainValidNormalizedSlots()
    {
        Assert.Equal(4, AudioPluginPresets.AllPresets.Count);
        Assert.Empty(AudioPluginPresets.DefaultFlat.Slots);
        Assert.Equal(3, AudioPluginPresets.VoiceClarity.Slots.Count);
        Assert.Equal(4, AudioPluginPresets.BroadcastWarm.Slots.Count);
        Assert.Equal(2, AudioPluginPresets.LowLatencyMonitor.Slots.Count);

        foreach (AudioPluginPreset preset in AudioPluginPresets.AllPresets)
        {
            Assert.False(string.IsNullOrWhiteSpace(preset.Id));
            Assert.False(string.IsNullOrWhiteSpace(preset.Name));
            Assert.Same(preset, AudioPluginPresets.FindByIdOrName(preset.Id));
            Assert.Same(preset, AudioPluginPresets.FindByIdOrName(preset.Name));
            Assert.Same(preset, AudioPluginPresets.FindByIdOrName(preset.Name.ToUpperInvariant()));

            foreach (AudioPluginSlot slot in preset.Slots)
            {
                Assert.InRange(slot.StageGain, AudioPluginSlot.MinStageGain, AudioPluginSlot.MaxStageGain);
                Assert.InRange(slot.Mix, AudioPluginSlot.MinMix, AudioPluginSlot.MaxMix);
                Assert.NotEmpty(slot.Parameters);
                foreach (AudioPluginParameter param in slot.Parameters)
                {
                    Assert.True(param.MinValue <= param.MaxValue);
                    Assert.InRange(param.DefaultValue, param.MinValue, param.MaxValue);
                    Assert.InRange(param.Value, param.MinValue, param.MaxValue);
                    Assert.True(param.Step > 0);
                }
            }
        }

        Assert.Null(AudioPluginPresets.FindByIdOrName("does-not-exist"));
        Assert.Null(AudioPluginPresets.FindByIdOrName("   "));
    }

    [Fact]
    public void RackState_AddRemoveReorderBypass_WorksCorrectly()
    {
        AudioPluginRackState state = AudioPluginRackState.CreateDefault();
        Assert.Empty(state.Slots);
        Assert.Equal(0, state.ActiveSlotCount);

        Assert.True(state.AddSlot(AudioPluginKind.NoiseGate));
        Assert.True(state.AddSlot(AudioPluginKind.ParametricEq));
        Assert.True(state.AddSlot(AudioPluginKind.Compressor));
        Assert.Equal(3, state.Slots.Count);
        Assert.Equal(3, state.ActiveSlotCount);
        Assert.Equal(AudioPluginPresets.CustomPresetId, state.ActivePresetId);

        string gateId = state.Slots[0].Id;
        string eqId = state.Slots[1].Id;
        string compId = state.Slots[2].Id;

        Assert.False(state.MoveSlotUp(gateId));
        Assert.False(state.MoveSlotDown(compId));

        Assert.True(state.MoveSlotDown(gateId));
        Assert.Equal(eqId, state.Slots[0].Id);
        Assert.Equal(gateId, state.Slots[1].Id);
        Assert.Equal(compId, state.Slots[2].Id);

        Assert.True(state.MoveSlotUp(compId));
        Assert.Equal(eqId, state.Slots[0].Id);
        Assert.Equal(compId, state.Slots[1].Id);
        Assert.Equal(gateId, state.Slots[2].Id);

        Assert.True(state.ToggleSlotBypass(compId));
        Assert.True(state.Slots[1].Bypassed);
        Assert.Equal(2, state.ActiveSlotCount);

        state.SafeModeEnabled = true;
        Assert.Equal(0, state.ActiveSlotCount);
        state.SafeModeEnabled = false;
        Assert.Equal(2, state.ActiveSlotCount);

        Assert.True(state.SetSlotBypass(compId, false));
        Assert.False(state.Slots[1].Bypassed);
        Assert.False(state.ToggleSlotBypass("missing-slot"));

        Assert.True(state.RemoveSlot(gateId));
        Assert.Equal(2, state.Slots.Count);
        Assert.False(state.RemoveSlot(gateId));

        Assert.True(state.RemoveSlot(eqId));
        Assert.True(state.RemoveSlot(compId));
        Assert.Empty(state.Slots);
        Assert.Equal(AudioPluginPresets.DefaultFlatId, state.ActivePresetId);
    }

    [Fact]
    public void RackState_EnforcesMaxSlotsAndDeduplicatesIdsOnNormalize()
    {
        AudioPluginRackState state = AudioPluginRackState.CreateDefault();
        for (int i = 0; i < AudioPluginRackState.MaxSlots; i++)
        {
            Assert.True(state.AddSlot(AudioPluginKind.Limiter));
        }

        Assert.False(state.AddSlot(AudioPluginKind.Compressor));
        Assert.Equal(AudioPluginRackState.MaxSlots, state.Slots.Count);

        var dupState = new AudioPluginRackState
        {
            BufferSizeFrames = 999,
            ActivePresetId = "   ",
            Slots =
            [
                AudioPluginCatalog.CreateSlot(AudioPluginKind.NoiseGate, id: "dup"),
                AudioPluginCatalog.CreateSlot(AudioPluginKind.Limiter, id: "dup"),
            ],
        };

        dupState.Normalize();
        Assert.Equal(512, dupState.BufferSizeFrames);
        Assert.Equal(AudioPluginPresets.DefaultFlatId, dupState.ActivePresetId);
        Assert.NotEqual(dupState.Slots[0].Id, dupState.Slots[1].Id);
    }

    [Fact]
    public void Parameters_AndSlotGains_ClampOutOfRangeAndNonFiniteValues()
    {
        var param = new AudioPluginParameter("threshold_db", "Threshold", "dB", -60.0, 0.0, -18.0, 0.5, -18.0);
        Assert.Equal(-60.0, param.ClampValue(-120.0));
        Assert.Equal(0.0, param.ClampValue(12.0));
        Assert.Equal(-18.0, param.ClampValue(double.NaN));
        Assert.Equal(-18.0, param.ClampValue(double.PositiveInfinity));

        var swapped = new AudioPluginParameter("x", "X", "dB", 10.0, -10.0, 99.0, 0.0, double.NegativeInfinity).Normalized();
        Assert.Equal(-10.0, swapped.MinValue);
        Assert.Equal(10.0, swapped.MaxValue);
        Assert.Equal(10.0, swapped.DefaultValue);
        Assert.Equal(10.0, swapped.Value);
        Assert.True(swapped.Step > 0.0);

        AudioPluginSlot slot = AudioPluginCatalog.CreateSlot(
            AudioPluginKind.Compressor,
            stageGain: 5.0,
            mix: -1.0,
            parameterOverrides: new Dictionary<string, double>
            {
                ["ratio"] = 999.0,
                ["threshold_db"] = -200.0,
            });

        Assert.Equal(AudioPluginSlot.MaxStageGain, slot.StageGain);
        Assert.Equal(AudioPluginSlot.MinMix, slot.Mix);
        Assert.Equal(20.0, slot.Parameters.First(p => p.Id == "ratio").Value);
        Assert.Equal(-60.0, slot.Parameters.First(p => p.Id == "threshold_db").Value);

        Assert.Equal(AudioPluginSlot.DefaultStageGain, AudioPluginSlot.ClampStageGain(double.NaN));
        Assert.Equal(AudioPluginSlot.DefaultMix, AudioPluginSlot.ClampMix(double.PositiveInfinity));

        AudioPluginSlot updated = slot.WithParameterValue("ratio", 6.5).WithStageGain(1.4).WithMix(0.6);
        Assert.Equal(6.5, updated.Parameters.First(p => p.Id == "ratio").Value);
        Assert.Equal(1.4, updated.StageGain);
        Assert.Equal(0.6, updated.Mix);

        AudioPluginSlot reset = updated.ResetParametersToDefault();
        Assert.Equal(AudioPluginSlot.DefaultStageGain, reset.StageGain);
        Assert.Equal(AudioPluginSlot.DefaultMix, reset.Mix);
        Assert.Equal(3.5, reset.Parameters.First(p => p.Id == "ratio").Value);
    }

    [Fact]
    public void ApplyPreset_ReplacesSlotsWithFreshIds()
    {
        AudioPluginRackState state = AudioPluginRackState.CreateDefault();
        Assert.True(state.ApplyPreset("Broadcast Warm"));
        Assert.Equal(AudioPluginPresets.BroadcastWarmId, state.ActivePresetId);
        Assert.Equal(4, state.Slots.Count);

        string firstId = state.Slots[0].Id;
        Assert.True(state.ApplyPreset(AudioPluginPresets.BroadcastWarmId));
        Assert.NotEqual(firstId, state.Slots[0].Id);
        Assert.False(state.ApplyPreset("nonexistent"));
        Assert.Equal(4, state.Slots.Count);
    }

    [Fact]
    public void BufferSizeClamping_SnapsToSupportedTiers()
    {
        Assert.Equal(128, AudioPluginRackState.ClampBufferSize(64));
        Assert.Equal(128, AudioPluginRackState.ClampBufferSize(128));
        Assert.Equal(256, AudioPluginRackState.ClampBufferSize(256));
        Assert.Equal(512, AudioPluginRackState.ClampBufferSize(512));
        Assert.Equal(512, AudioPluginRackState.ClampBufferSize(1024));
    }

    [Fact]
    public void ThemeMode_ParsingAndDefaults_AreSafe()
    {
        Assert.Equal(AppThemeMode.System, AppThemeModeExtensions.Parse(null));
        Assert.Equal(AppThemeMode.System, AppThemeModeExtensions.Parse(""));
        Assert.Equal(AppThemeMode.System, AppThemeModeExtensions.Parse("system"));
        Assert.Equal(AppThemeMode.System, AppThemeModeExtensions.Parse("Default"));
        Assert.Equal(AppThemeMode.System, AppThemeModeExtensions.Parse("unknown"));
        Assert.Equal(AppThemeMode.Light, AppThemeModeExtensions.Parse("Light"));
        Assert.Equal(AppThemeMode.Dark, AppThemeModeExtensions.Parse("  DARK "));

        Assert.Equal("system", AppThemeMode.System.ToTag());
        Assert.Equal("light", AppThemeMode.Light.ToTag());
        Assert.Equal("dark", AppThemeMode.Dark.ToTag());
        Assert.Equal(AppThemeMode.System, ((AppThemeMode)999).Normalize());
    }

    [Fact]
    public void RackAndAppearance_JsonRoundTrip_AndMalformedFallback()
    {
        AudioPluginRackState rack = AudioPluginRackState.CreateDefault();
        rack.ApplyPreset(AudioPluginPresets.VoiceClarityId);
        rack.BufferSizeFrames = 512;
        rack.SafeModeEnabled = true;
        rack.UpdateParameter(rack.Slots[1].Id, "mid_gain_db", 4.5);
        rack.SetSlotBypass(rack.Slots[0].Id, true);

        string rackJson = AudioPluginRackSerializer.SerializeRack(rack);
        AudioPluginRackState restoredRack = AudioPluginRackSerializer.DeserializeRackOrDefault(rackJson);
        Assert.Equal(512, restoredRack.BufferSizeFrames);
        Assert.True(restoredRack.SafeModeEnabled);
        Assert.Equal(3, restoredRack.Slots.Count);
        Assert.True(restoredRack.Slots[0].Bypassed);
        Assert.Equal(4.5, restoredRack.Slots[1].Parameters.First(p => p.Id == "mid_gain_db").Value);

        // Verify corrupt/out-of-bounds JSON payload clamps safely via JsonSerializer.Serialize (no raw strings).
        var dirtyPayload = new Dictionary<string, object>
        {
            ["active_preset_id"] = "custom",
            ["buffer_size_frames"] = 9999,
            ["slots"] = new[]
            {
                new Dictionary<string, object>
                {
                    ["id"] = "s1",
                    ["kind"] = "compressor",
                    ["name"] = "Comp",
                    ["bypassed"] = false,
                    ["stage_gain"] = 9.0,
                    ["mix"] = -2.0,
                    ["parameters"] = Array.Empty<object>(),
                },
            },
        };
        string dirtyJson = JsonSerializer.Serialize(dirtyPayload);
        AudioPluginRackState cleaned = AudioPluginRackSerializer.DeserializeRackOrDefault(dirtyJson);
        Assert.Equal(512, cleaned.BufferSizeFrames);
        Assert.Single(cleaned.Slots);
        Assert.Equal(AudioPluginSlot.MaxStageGain, cleaned.Slots[0].StageGain);
        Assert.Equal(AudioPluginSlot.MinMix, cleaned.Slots[0].Mix);
        Assert.Equal(5, cleaned.Slots[0].Parameters.Count);

        AudioPluginRackState fallbackRack = AudioPluginRackSerializer.DeserializeRackOrDefault("{not valid json");
        Assert.Empty(fallbackRack.Slots);
        Assert.Equal(AudioPluginPresets.DefaultFlatId, fallbackRack.ActivePresetId);

        var appearance = new AudioAppearancePreferences(
            ThemeMode: AppThemeMode.Light,
            CompactDensity: true,
            AnimationsEnabled: false,
            ShowHiddenChannels: true,
            LanguageCode: "zh-Hans",
            MinimizeToTray: true,
            ConfirmBeforeDisconnect: false,
            AutoReconnectEnabled: false,
            ForceTurnRelay: true);

        string appearanceJson = AudioPluginRackSerializer.SerializeAppearance(appearance);
        AudioAppearancePreferences restoredAppearance = AudioPluginRackSerializer.DeserializeAppearanceOrDefault(appearanceJson);
        Assert.Equal(appearance, restoredAppearance);

        AudioAppearancePreferences fallbackAppearance = AudioPluginRackSerializer.DeserializeAppearanceOrDefault("");
        Assert.Equal(AudioAppearancePreferences.CreateDefault(), fallbackAppearance);
    }

    [Fact]
    public void Appearance_RoundTripsVadOnboardingAndDefaultsToNotCompleted()
    {
        Assert.False(AudioPluginRackSerializer.DeserializeAppearanceOrDefault("{}").VadOnboardingCompleted);
        string json = AudioPluginRackSerializer.SerializeAppearance(new AudioAppearancePreferences(VadOnboardingCompleted: true));
        Assert.True(AudioPluginRackSerializer.DeserializeAppearanceOrDefault(json).VadOnboardingCompleted);
    }

    [Theory]
    [InlineData(null, false, "…")]
    [InlineData(28L, false, "28 ms")]
    [InlineData(null, true, "Offline")]
    public void FormatPingLabel_SeparatesPendingFromOffline(long? ms, bool failed, string expected) =>
        Assert.Equal(expected, WorkspaceFormatting.FormatPingLabel(ms, failed));
}
