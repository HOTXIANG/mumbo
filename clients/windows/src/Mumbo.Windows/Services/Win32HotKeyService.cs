using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Win32 <c>RegisterHotKey</c> / <c>UnregisterHotKey</c> helper with window subclassing
/// (<c>WM_HOTKEY</c>) and key-release polling for global push-to-talk shortcuts.
/// </summary>
public sealed partial class Win32HotKeyService : IDisposable
{
    private const int DefaultHotKeyId = 0x4D55; // "MU"
    private const nuint SubclassId = 0x4D5501;
    private const uint WmHotKey = 0x0312;
    private const uint WmNcDestroy = 0x0082;
    private const int KeyDownMask = 0x8000;
    private static readonly TimeSpan PollInterval = TimeSpan.FromMilliseconds(25);
    private static readonly ConcurrentDictionary<nint, WeakReference<Win32HotKeyService>> ActiveInstances = new();

    private readonly object _sync = new();
    private nint _hwnd;
    private uint _virtualKey;
    private bool _isRegistered;
    private bool _isSubclassed;
    private bool _isHotKeyDown;
    private Timer? _releasePollTimer;

    public event EventHandler? HotKeyPressed;

    public event EventHandler? HotKeyReleased;

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool RegisterHotKey(nint hWnd, int id, uint fsModifiers, uint vk);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool UnregisterHotKey(nint hWnd, int id);

    [LibraryImport("user32.dll")]
    private static partial short GetAsyncKeyState(int vKey);

    [LibraryImport("comctl32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool SetWindowSubclass(
        nint hWnd,
        delegate* unmanaged[Stdcall]<nint, uint, nuint, nint, nuint, nuint, nint> pfnSubclass,
        nuint uIdSubclass,
        nuint dwRefData);

    [LibraryImport("comctl32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool RemoveWindowSubclass(
        nint hWnd,
        delegate* unmanaged[Stdcall]<nint, uint, nuint, nint, nuint, nuint, nint> pfnSubclass,
        nuint uIdSubclass);

    [LibraryImport("comctl32.dll")]
    private static partial nint DefSubclassProc(
        nint hWnd,
        uint uMsg,
        nuint wParam,
        nint lParam);

    public bool IsRegistered
    {
        get
        {
            lock (_sync)
            {
                return _isRegistered;
            }
        }
    }

    public bool IsHotKeyDown
    {
        get
        {
            lock (_sync)
            {
                return _isHotKeyDown;
            }
        }
    }

    public unsafe bool Register(nint hwnd, GlobalHotkeyConfig config)
    {
        ArgumentNullException.ThrowIfNull(config);
        if (hwnd == nint.Zero || !config.IsValid)
        {
            return false;
        }

        Unregister();

        ActiveInstances[hwnd] = new WeakReference<Win32HotKeyService>(this);
        if (!SetWindowSubclass(hwnd, &SubclassCallback, SubclassId, 0))
        {
            ActiveInstances.TryRemove(hwnd, out _);
            return false;
        }

        if (!RegisterHotKey(hwnd, DefaultHotKeyId, config.Modifiers, config.VirtualKey))
        {
            RemoveWindowSubclass(hwnd, &SubclassCallback, SubclassId);
            ActiveInstances.TryRemove(hwnd, out _);
            return false;
        }

        lock (_sync)
        {
            _hwnd = hwnd;
            _virtualKey = config.VirtualKey;
            _isSubclassed = true;
            _isRegistered = true;
        }

        return true;
    }

    public unsafe void Unregister()
    {
        nint hwnd;
        bool wasRegistered;
        bool wasSubclassed;
        bool wasDown;
        Timer? timer;

        lock (_sync)
        {
            hwnd = _hwnd;
            wasRegistered = _isRegistered;
            wasSubclassed = _isSubclassed;
            wasDown = _isHotKeyDown;
            timer = _releasePollTimer;

            _hwnd = nint.Zero;
            _virtualKey = 0;
            _isRegistered = false;
            _isSubclassed = false;
            _isHotKeyDown = false;
            _releasePollTimer = null;
        }

        timer?.Dispose();

        if (hwnd != nint.Zero)
        {
            ActiveInstances.TryRemove(hwnd, out _);
            if (wasSubclassed)
            {
                RemoveWindowSubclass(hwnd, &SubclassCallback, SubclassId);
            }

            if (wasRegistered)
            {
                UnregisterHotKey(hwnd, DefaultHotKeyId);
            }
        }

        if (wasDown)
        {
            HotKeyReleased?.Invoke(this, EventArgs.Empty);
        }
    }

    public void Dispose() => Unregister();

    private void OnWmHotKey()
    {
        Timer? oldTimer = null;
        lock (_sync)
        {
            if (!_isRegistered || _isHotKeyDown)
            {
                return;
            }

            _isHotKeyDown = true;
            oldTimer = _releasePollTimer;
            _releasePollTimer = new Timer(PollKeyRelease, null, PollInterval, PollInterval);
        }

        oldTimer?.Dispose();
        HotKeyPressed?.Invoke(this, EventArgs.Empty);
    }

    private void PollKeyRelease(object? state)
    {
        uint virtualKey;
        lock (_sync)
        {
            if (!_isHotKeyDown || _virtualKey == 0)
            {
                return;
            }

            virtualKey = _virtualKey;
        }

        if ((GetAsyncKeyState((int)virtualKey) & KeyDownMask) != 0)
        {
            return;
        }

        Timer? timer;
        lock (_sync)
        {
            if (!_isHotKeyDown)
            {
                return;
            }

            _isHotKeyDown = false;
            timer = _releasePollTimer;
            _releasePollTimer = null;
        }

        timer?.Dispose();
        HotKeyReleased?.Invoke(this, EventArgs.Empty);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static nint SubclassCallback(
        nint hWnd,
        uint uMsg,
        nuint wParam,
        nint lParam,
        nuint uIdSubclass,
        nuint dwRefData)
    {
        try
        {
            if (uMsg == WmHotKey && wParam == DefaultHotKeyId)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32HotKeyService>? weakRef)
                    && weakRef.TryGetTarget(out Win32HotKeyService? service))
                {
                    service.OnWmHotKey();
                }

                return nint.Zero;
            }

            if (uMsg == WmNcDestroy)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32HotKeyService>? weakRef)
                    && weakRef.TryGetTarget(out Win32HotKeyService? service))
                {
                    service.Unregister();
                }
            }
        }
        catch
        {
            // Never let managed exceptions unwind across a native Win32 callback boundary.
        }

        return DefSubclassProc(hWnd, uMsg, wParam, lParam);
    }
}
