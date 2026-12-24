using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class PttHotkeyStateMachineTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 24, 12, 0, 0, TimeSpan.Zero);

    [Fact]
    public void ChordPressAndReleaseDeduplicatesRepeats()
    {
        var sm = new PttHotkeyStateMachine();
        Assert.Equal(PttTransition.None, sm.Configure(GlobalHotkeyConfig.DefaultPtt()));

        Assert.Equal(PttTransition.None, sm.HandleKeyEvent(PttHotkeyStateMachine.VkLControl, true, T0));
        Assert.Equal(PttTransition.None, sm.HandleKeyEvent(PttHotkeyStateMachine.VkRShift, true, T0.AddMilliseconds(10)));
        Assert.Equal(PttTransition.Pressed, sm.HandleKeyEvent(0x20, true, T0.AddMilliseconds(20)));
        Assert.True(sm.IsActive);

        // Auto-repeat while held must not re-fire Pressed.
        Assert.Equal(PttTransition.None, sm.HandleKeyEvent(0x20, true, T0.AddMilliseconds(100)));
        Assert.True(sm.IsActive);

        // Release primary key triggers Released cleanly.
        Assert.Equal(PttTransition.Released, sm.HandleKeyEvent(0x20, false, T0.AddMilliseconds(500)));
        Assert.False(sm.IsActive);
        Assert.Equal(PttReleaseReason.KeyUp, sm.LastReleaseReason);

        // Extra key-up is ignored.
        Assert.Equal(PttTransition.None, sm.HandleKeyEvent(0x20, false, T0.AddMilliseconds(520)));
    }

    [Fact]
    public void ReleasingOneOfTwoHeldShiftKeysKeepsPttActive()
    {
        var sm = new PttHotkeyStateMachine();
        sm.Configure(GlobalHotkeyConfig.DefaultPtt());

        sm.HandleKeyEvent(PttHotkeyStateMachine.VkLControl, true, T0);
        sm.HandleKeyEvent(PttHotkeyStateMachine.VkLShift, true, T0);
        sm.HandleKeyEvent(PttHotkeyStateMachine.VkRShift, true, T0);
        Assert.Equal(PttTransition.Pressed, sm.HandleKeyEvent(0x20, true, T0.AddMilliseconds(10)));

        // Releasing LShift while RShift is still down must keep PTT active.
        Assert.Equal(PttTransition.None, sm.HandleKeyEvent(PttHotkeyStateMachine.VkLShift, false, T0.AddMilliseconds(50)));
        Assert.True(sm.IsActive);

        // Releasing RShift drops the required Shift modifier and forces release.
        Assert.Equal(PttTransition.Released, sm.HandleKeyEvent(PttHotkeyStateMachine.VkRShift, false, T0.AddMilliseconds(80)));
        Assert.False(sm.IsActive);
        Assert.Equal(PttReleaseReason.ModifierReleased, sm.LastReleaseReason);
    }

    [Fact]
    public void ExtraUnexpectedModifierPreventsAccidentalActivation()
    {
        var sm = new PttHotkeyStateMachine();
        sm.Configure(GlobalHotkeyConfig.DefaultPtt());

        sm.HandleKeyEvent(PttHotkeyStateMachine.VkLControl, true, T0);
        sm.HandleKeyEvent(PttHotkeyStateMachine.VkLShift, true, T0);
        sm.HandleKeyEvent(PttHotkeyStateMachine.VkLMenu, true, T0); // Alt not in Ctrl+Shift+Space

        Assert.Equal(PttTransition.None, sm.HandleKeyEvent(0x20, true, T0.AddMilliseconds(10)));
        Assert.False(sm.IsActive);
    }

    [Fact]
    public void SyncModifiersEnablesChordStartedBeforeHookAttached()
    {
        var sm = new PttHotkeyStateMachine();
        sm.Configure(GlobalHotkeyConfig.DefaultPtt());

        sm.SyncModifiers(altDown: false, controlDown: true, shiftDown: true, winDown: false);
        Assert.Equal(PttTransition.Pressed, sm.HandleKeyEvent(0x20, true, T0));
        Assert.True(sm.IsActive);
    }

    [Fact]
    public void SingleModifierKeyBindingWorksWithoutExtraModifiers()
    {
        var sm = new PttHotkeyStateMachine();
        sm.Configure(new GlobalHotkeyConfig(0, PttHotkeyStateMachine.VkRControl, "Right Ctrl"));

        Assert.Equal(PttTransition.Pressed, sm.HandleKeyEvent(PttHotkeyStateMachine.VkRControl, true, T0));
        Assert.True(sm.IsActive);
        Assert.Equal(PttTransition.Released, sm.HandleKeyEvent(PttHotkeyStateMachine.VkRControl, false, T0.AddSeconds(1)));
        Assert.False(sm.IsActive);
        Assert.Equal(PttReleaseReason.KeyUp, sm.LastReleaseReason);
    }

    [Fact]
    public void FailsafeReleasesOnHardwareKeyUpModifierDropAndTimeout()
    {
        var sm = new PttHotkeyStateMachine(maxHoldDuration: TimeSpan.FromSeconds(5));
        sm.Configure(GlobalHotkeyConfig.DefaultPtt());

        // Hardware key-up poll releases stuck key.
        sm.ActivateFromFallback(T0);
        Assert.Equal(PttTransition.None, sm.EvaluateFailsafe(T0.AddSeconds(1), true, true));
        Assert.Equal(PttTransition.Released, sm.EvaluateFailsafe(T0.AddSeconds(1), false, true));
        Assert.Equal(PttReleaseReason.HardwareKeyUpPoll, sm.LastReleaseReason);

        // Lost modifier key-up releases stuck key.
        sm.ActivateFromFallback(T0.AddSeconds(2));
        Assert.Equal(PttTransition.Released, sm.EvaluateFailsafe(T0.AddSeconds(3), true, false));
        Assert.Equal(PttReleaseReason.ModifierReleased, sm.LastReleaseReason);

        // Max hold timeout releases stuck key even if polling claims key is still down.
        sm.ActivateFromFallback(T0.AddSeconds(4));
        Assert.Equal(PttTransition.None, sm.EvaluateFailsafe(T0.AddSeconds(8), true, true));
        Assert.Equal(PttTransition.Released, sm.EvaluateFailsafe(T0.AddSeconds(9), true, true));
        Assert.Equal(PttReleaseReason.StuckKeyTimeout, sm.LastReleaseReason);
    }

    [Fact]
    public void ForceReleaseHandlesDisconnectFocusLossAndReconfigure()
    {
        var sm = new PttHotkeyStateMachine();
        sm.Configure(GlobalHotkeyConfig.DefaultPtt());

        sm.ActivateFromFallback(T0);
        Assert.Equal(PttTransition.Released, sm.ForceRelease(PttReleaseReason.Disconnected));
        Assert.False(sm.IsActive);
        Assert.Equal(PttReleaseReason.Disconnected, sm.LastReleaseReason);

        sm.ActivateFromFallback(T0.AddSeconds(1));
        Assert.Equal(PttTransition.Released, sm.ForceRelease(PttReleaseReason.FocusLost));
        Assert.Equal(PttReleaseReason.FocusLost, sm.LastReleaseReason);

        sm.ActivateFromFallback(T0.AddSeconds(2));
        Assert.Equal(PttTransition.Released, sm.Configure(new GlobalHotkeyConfig(0, 0x78, "F9")));
        Assert.Equal(PttReleaseReason.Reconfigured, sm.LastReleaseReason);
        Assert.False(sm.IsActive);
    }

    [Fact]
    public void NormalizeModifiersStripsNoRepeatFlag()
    {
        uint raw = GlobalHotkeyConfig.ModControl | GlobalHotkeyConfig.ModShift | GlobalHotkeyConfig.ModNoRepeat;
        Assert.Equal(GlobalHotkeyConfig.ModControl | GlobalHotkeyConfig.ModShift, PttHotkeyStateMachine.NormalizeModifiers(raw));
    }
}
