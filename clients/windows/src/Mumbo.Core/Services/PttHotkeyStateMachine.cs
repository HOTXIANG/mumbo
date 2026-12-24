namespace Mumbo.Core.Services;

/// <summary>
/// Transition produced by <see cref="PttHotkeyStateMachine"/> after processing
/// a key event, failsafe poll, focus change, or lifecycle event.
/// </summary>
public enum PttTransition
{
    None,
    Pressed,
    Released,
}

/// <summary>
/// Diagnostic reason recorded when push-to-talk is released.
/// </summary>
public enum PttReleaseReason
{
    None,
    KeyUp,
    ModifierReleased,
    HardwareKeyUpPoll,
    StuckKeyTimeout,
    FocusLost,
    Disconnected,
    Teardown,
    ModeChanged,
    Reconfigured,
}

/// <summary>
/// Platform-agnostic press-and-release state machine for global push-to-talk
/// hotkeys with left/right modifier tracking, key-repeat deduplication, and
/// stuck-key failsafe guards.
/// </summary>
public sealed class PttHotkeyStateMachine
{
    public const uint VkShift = 0x10;
    public const uint VkControl = 0x11;
    public const uint VkMenu = 0x12;
    public const uint VkLShift = 0xA0;
    public const uint VkRShift = 0xA1;
    public const uint VkLControl = 0xA2;
    public const uint VkRControl = 0xA3;
    public const uint VkLMenu = 0xA4;
    public const uint VkRMenu = 0xA5;
    public const uint VkLWin = 0x5B;
    public const uint VkRWin = 0x5C;

    private const uint SupportedModifiersMask =
        GlobalHotkeyConfig.ModAlt
        | GlobalHotkeyConfig.ModControl
        | GlobalHotkeyConfig.ModShift
        | GlobalHotkeyConfig.ModWin;

    public static readonly TimeSpan DefaultMaxHoldDuration = TimeSpan.FromSeconds(120);

    private readonly TimeSpan _maxHoldDuration;
    private GlobalHotkeyConfig? _config;
    private bool _lShiftDown;
    private bool _rShiftDown;
    private bool _genericShiftDown;
    private bool _lCtrlDown;
    private bool _rCtrlDown;
    private bool _genericCtrlDown;
    private bool _lAltDown;
    private bool _rAltDown;
    private bool _genericAltDown;
    private bool _lWinDown;
    private bool _rWinDown;
    private bool _isActive;
    private DateTimeOffset? _pressedAtUtc;
    private DateTimeOffset? _lastActivityUtc;
    private PttReleaseReason _lastReleaseReason = PttReleaseReason.None;

    public PttHotkeyStateMachine(TimeSpan? maxHoldDuration = null)
    {
        TimeSpan duration = maxHoldDuration ?? DefaultMaxHoldDuration;
        if (duration <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(maxHoldDuration), "Max hold duration must be positive.");
        }

        _maxHoldDuration = duration;
    }

    public GlobalHotkeyConfig? Config => _config;

    public TimeSpan MaxHoldDuration => _maxHoldDuration;

    public bool IsActive => _isActive;

    public DateTimeOffset? PressedAtUtc => _pressedAtUtc;

    public DateTimeOffset? LastActivityUtc => _lastActivityUtc;

    public PttReleaseReason LastReleaseReason => _lastReleaseReason;

    public bool IsShiftDown => _lShiftDown || _rShiftDown || _genericShiftDown;

    public bool IsControlDown => _lCtrlDown || _rCtrlDown || _genericCtrlDown;

    public bool IsAltDown => _lAltDown || _rAltDown || _genericAltDown;

    public bool IsWinDown => _lWinDown || _rWinDown;

    /// <summary>
    /// Updates the active hotkey configuration. Releases PTT immediately if active.
    /// </summary>
    public PttTransition Configure(GlobalHotkeyConfig? config)
    {
        _config = config is { IsValid: true } ? config : null;
        ResetModifiers();
        return ForceRelease(PttReleaseReason.Reconfigured);
    }

    /// <summary>
    /// Refreshes modifier state from hardware polling (e.g. <c>GetAsyncKeyState</c>)
    /// so chords started prior to hook registration still trigger accurately.
    /// </summary>
    public void SyncModifiers(bool altDown, bool controlDown, bool shiftDown, bool winDown)
    {
        _genericAltDown = altDown;
        _genericCtrlDown = controlDown;
        _genericShiftDown = shiftDown;
        if (!altDown)
        {
            _lAltDown = false;
            _rAltDown = false;
        }

        if (!controlDown)
        {
            _lCtrlDown = false;
            _rCtrlDown = false;
        }

        if (!shiftDown)
        {
            _lShiftDown = false;
            _rShiftDown = false;
        }

        if (!winDown)
        {
            _lWinDown = false;
            _rWinDown = false;
        }
        else if (!_lWinDown && !_rWinDown)
        {
            _lWinDown = true;
        }
    }

    /// <summary>
    /// Processes a raw key-down or key-up event and returns any PTT state transition.
    /// Repeated key-down events while active are deduplicated.
    /// </summary>
    public PttTransition HandleKeyEvent(uint virtualKey, bool isKeyDown, DateTimeOffset nowUtc)
    {
        UpdateModifierState(virtualKey, isKeyDown);

        GlobalHotkeyConfig? config = _config;
        if (config is null || !config.IsValid)
        {
            return ForceRelease(PttReleaseReason.Reconfigured);
        }

        bool isPrimaryKey = IsMatchingVirtualKey(virtualKey, config.VirtualKey);
        if (isKeyDown)
        {
            if (_isActive)
            {
                if (isPrimaryKey)
                {
                    _lastActivityUtc = nowUtc;
                }

                return PttTransition.None;
            }

            if (isPrimaryKey && MatchesExactModifiers(config.Modifiers))
            {
                _isActive = true;
                _pressedAtUtc = nowUtc;
                _lastActivityUtc = nowUtc;
                _lastReleaseReason = PttReleaseReason.None;
                return PttTransition.Pressed;
            }

            return PttTransition.None;
        }

        if (!_isActive)
        {
            return PttTransition.None;
        }

        if (isPrimaryKey)
        {
            return ReleaseInternal(PttReleaseReason.KeyUp);
        }

        if (!AreRequiredModifiersHeld(config.Modifiers))
        {
            return ReleaseInternal(PttReleaseReason.ModifierReleased);
        }

        return PttTransition.None;
    }

    /// <summary>
    /// Activates PTT from a fallback backend (e.g. <c>RegisterHotKey</c>) that
    /// reports key-down notifications without distinct key-up messages.
    /// </summary>
    public PttTransition ActivateFromFallback(DateTimeOffset nowUtc)
    {
        if (_config is not { IsValid: true } || _isActive)
        {
            if (_isActive)
            {
                _lastActivityUtc = nowUtc;
            }

            return PttTransition.None;
        }

        _isActive = true;
        _pressedAtUtc = nowUtc;
        _lastActivityUtc = nowUtc;
        _lastReleaseReason = PttReleaseReason.None;
        return PttTransition.Pressed;
    }

    /// <summary>
    /// Evaluates stuck-key failsafes using hardware key state and elapsed hold time.
    /// </summary>
    public PttTransition EvaluateFailsafe(
        DateTimeOffset nowUtc,
        bool isPrimaryKeyPhysicallyDown,
        bool areRequiredModifiersPhysicallyDown)
    {
        if (!_isActive)
        {
            return PttTransition.None;
        }

        if (!isPrimaryKeyPhysicallyDown)
        {
            ResetModifiersIfReleased(areRequiredModifiersPhysicallyDown);
            return ReleaseInternal(PttReleaseReason.HardwareKeyUpPoll);
        }

        if (!areRequiredModifiersPhysicallyDown)
        {
            ResetModifiersIfReleased(areRequiredModifiersPhysicallyDown: false);
            return ReleaseInternal(PttReleaseReason.ModifierReleased);
        }

        if (_pressedAtUtc is DateTimeOffset pressedAt && nowUtc - pressedAt >= _maxHoldDuration)
        {
            return ReleaseInternal(PttReleaseReason.StuckKeyTimeout);
        }

        return PttTransition.None;
    }

    /// <summary>
    /// Forces PTT release when active (disconnect, focus-loss fallback, mode change, or teardown).
    /// </summary>
    public PttTransition ForceRelease(PttReleaseReason reason)
    {
        if (!_isActive)
        {
            return PttTransition.None;
        }

        return ReleaseInternal(reason);
    }

    /// <summary>
    /// Returns the modifier flags stripped of non-modifier bits such as <see cref="GlobalHotkeyConfig.ModNoRepeat"/>.
    /// </summary>
    public static uint NormalizeModifiers(uint modifiers) => modifiers & SupportedModifiersMask;

    public bool AreRequiredModifiersHeld(uint configuredModifiers)
    {
        uint required = NormalizeModifiers(configuredModifiers);
        if ((required & GlobalHotkeyConfig.ModAlt) != 0 && !IsAltDown)
        {
            return false;
        }

        if ((required & GlobalHotkeyConfig.ModControl) != 0 && !IsControlDown)
        {
            return false;
        }

        if ((required & GlobalHotkeyConfig.ModShift) != 0 && !IsShiftDown)
        {
            return false;
        }

        if ((required & GlobalHotkeyConfig.ModWin) != 0 && !IsWinDown)
        {
            return false;
        }

        return true;
    }

    private bool MatchesExactModifiers(uint configuredModifiers)
    {
        uint required = NormalizeModifiers(configuredModifiers);
        bool reqAlt = (required & GlobalHotkeyConfig.ModAlt) != 0;
        bool reqCtrl = (required & GlobalHotkeyConfig.ModControl) != 0;
        bool reqShift = (required & GlobalHotkeyConfig.ModShift) != 0;
        bool reqWin = (required & GlobalHotkeyConfig.ModWin) != 0;

        // If the primary key itself is a modifier (e.g. Shift with no extra modifiers),
        // ignore that modifier's own bit when validating exactness.
        uint primary = _config?.VirtualKey ?? 0;
        bool primaryIsShift = primary is VkShift or VkLShift or VkRShift;
        bool primaryIsCtrl = primary is VkControl or VkLControl or VkRControl;
        bool primaryIsAlt = primary is VkMenu or VkLMenu or VkRMenu;
        bool primaryIsWin = primary is VkLWin or VkRWin;

        if (!primaryIsAlt && IsAltDown != reqAlt)
        {
            return false;
        }

        if (!primaryIsCtrl && IsControlDown != reqCtrl)
        {
            return false;
        }

        if (!primaryIsShift && IsShiftDown != reqShift)
        {
            return false;
        }

        if (!primaryIsWin && IsWinDown != reqWin)
        {
            return false;
        }

        return true;
    }

    private void UpdateModifierState(uint virtualKey, bool isKeyDown)
    {
        switch (virtualKey)
        {
            case VkLShift:
                _lShiftDown = isKeyDown;
                if (!isKeyDown)
                {
                    _genericShiftDown = false;
                }

                break;
            case VkRShift:
                _rShiftDown = isKeyDown;
                if (!isKeyDown)
                {
                    _genericShiftDown = false;
                }

                break;
            case VkShift:
                _genericShiftDown = isKeyDown;
                if (!isKeyDown)
                {
                    _lShiftDown = false;
                    _rShiftDown = false;
                }

                break;
            case VkLControl:
                _lCtrlDown = isKeyDown;
                if (!isKeyDown)
                {
                    _genericCtrlDown = false;
                }

                break;
            case VkRControl:
                _rCtrlDown = isKeyDown;
                if (!isKeyDown)
                {
                    _genericCtrlDown = false;
                }

                break;
            case VkControl:
                _genericCtrlDown = isKeyDown;
                if (!isKeyDown)
                {
                    _lCtrlDown = false;
                    _rCtrlDown = false;
                }

                break;
            case VkLMenu:
                _lAltDown = isKeyDown;
                if (!isKeyDown)
                {
                    _genericAltDown = false;
                }

                break;
            case VkRMenu:
                _rAltDown = isKeyDown;
                if (!isKeyDown)
                {
                    _genericAltDown = false;
                }

                break;
            case VkMenu:
                _genericAltDown = isKeyDown;
                if (!isKeyDown)
                {
                    _lAltDown = false;
                    _rAltDown = false;
                }

                break;
            case VkLWin:
                _lWinDown = isKeyDown;
                break;
            case VkRWin:
                _rWinDown = isKeyDown;
                break;
        }
    }

    private static bool IsMatchingVirtualKey(uint incoming, uint configured)
    {
        if (incoming == configured)
        {
            return true;
        }

        return configured switch
        {
            VkShift => incoming is VkLShift or VkRShift,
            VkControl => incoming is VkLControl or VkRControl,
            VkMenu => incoming is VkLMenu or VkRMenu,
            _ => false,
        };
    }

    private PttTransition ReleaseInternal(PttReleaseReason reason)
    {
        _isActive = false;
        _pressedAtUtc = null;
        _lastActivityUtc = null;
        _lastReleaseReason = reason;
        return PttTransition.Released;
    }

    private void ResetModifiers()
    {
        _lShiftDown = false;
        _rShiftDown = false;
        _genericShiftDown = false;
        _lCtrlDown = false;
        _rCtrlDown = false;
        _genericCtrlDown = false;
        _lAltDown = false;
        _rAltDown = false;
        _genericAltDown = false;
        _lWinDown = false;
        _rWinDown = false;
    }

    private void ResetModifiersIfReleased(bool areRequiredModifiersPhysicallyDown)
    {
        if (!areRequiredModifiersPhysicallyDown)
        {
            ResetModifiers();
        }
    }
}
