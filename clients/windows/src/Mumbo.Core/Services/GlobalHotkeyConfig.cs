namespace Mumbo.Core.Services;

/// <summary>
/// Platform-agnostic descriptor for a Win32 global push-to-talk hotkey
/// registered via <c>RegisterHotKey</c>.
/// </summary>
public sealed record GlobalHotkeyConfig(
    uint Modifiers,
    uint VirtualKey,
    string DisplayLabel)
{
    public const uint ModAlt = 0x0001;
    public const uint ModControl = 0x0002;
    public const uint ModShift = 0x0004;
    public const uint ModWin = 0x0008;
    public const uint ModNoRepeat = 0x4000;

    /// <summary>Default PTT shortcut: Ctrl+Shift+Space.</summary>
    public static GlobalHotkeyConfig DefaultPtt() =>
        new(
            Modifiers: ModControl | ModShift | ModNoRepeat,
            VirtualKey: 0x20, // VK_SPACE
            DisplayLabel: "Ctrl+Shift+Space");

    public bool IsValid => VirtualKey != 0;
}
