using System.Runtime.InteropServices;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Win32 <c>RegisterHotKey</c> / <c>UnregisterHotKey</c> helper for global push-to-talk shortcuts.
/// </summary>
public sealed partial class Win32HotKeyService : IDisposable
{
    private const int DefaultHotKeyId = 0x4D55; // "MU"
    private nint _hwnd;
    private bool _isRegistered;

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool RegisterHotKey(nint hWnd, int id, uint fsModifiers, uint vk);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool UnregisterHotKey(nint hWnd, int id);

    public bool IsRegistered => _isRegistered;

    public bool Register(nint hwnd, GlobalHotkeyConfig config)
    {
        ArgumentNullException.ThrowIfNull(config);
        if (hwnd == nint.Zero || !config.IsValid)
        {
            return false;
        }

        Unregister();
        _hwnd = hwnd;
        _isRegistered = RegisterHotKey(hwnd, DefaultHotKeyId, config.Modifiers, config.VirtualKey);
        return _isRegistered;
    }

    public void Unregister()
    {
        if (_isRegistered && _hwnd != nint.Zero)
        {
            UnregisterHotKey(_hwnd, DefaultHotKeyId);
        }

        _isRegistered = false;
        _hwnd = nint.Zero;
    }

    public void Dispose() => Unregister();
}
