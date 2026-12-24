using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Active Win32 backend used for background push-to-talk hotkey detection.
/// </summary>
public enum Win32HotKeyBackend
{
    None,
    RawInput,
    RegisterHotKeyFallback,
}

/// <summary>
/// Win32 global hold-to-talk hotkey listener backed by Raw Input
/// (<c>RegisterRawInputDevices</c> with <c>RIDEV_INPUTSINK</c>) for true
/// background key-down/key-up detection without stealing focus, with
/// stuck-key failsafe polling and automatic fallback to <c>RegisterHotKey</c>.
/// </summary>
public sealed partial class Win32HotKeyService : IDisposable
{
    private const int DefaultHotKeyId = 0x4D55; // "MU"
    private const nuint SubclassId = 0x4D5501;

    private const uint WmInput = 0x00FF;
    private const uint WmHotKey = 0x0312;
    private const uint WmNcDestroy = 0x0082;

    private const ushort HidUsagePageGeneric = 0x01;
    private const ushort HidUsageGenericKeyboard = 0x06;
    private const uint RidevRemove = 0x00000001;
    private const uint RidevInputSink = 0x00000100;
    private const uint RidInput = 0x10000003;
    private const uint RimTypeKeyboard = 1;
    private const ushort RiKeyBreak = 0x0001;
    private const ushort RiKeyE0 = 0x0002;
    private const ushort KeyboardOverrunMakeCode = 0x00FF;
    private const uint MapVkVscToVkEx = 3;

    private const int KeyDownMask = 0x8000;
    private static readonly TimeSpan RawInputFailsafeInterval = TimeSpan.FromMilliseconds(100);
    private static readonly TimeSpan FallbackReleasePollInterval = TimeSpan.FromMilliseconds(25);
    private static readonly ConcurrentDictionary<nint, WeakReference<Win32HotKeyService>> ActiveInstances = new();

    private readonly object _sync = new();
    private readonly PttHotkeyStateMachine _stateMachine = new();
    private nint _hwnd;
    private WeakReference<Win32HotKeyService>? _selfRef;
    private GlobalHotkeyConfig? _config;
    private Win32HotKeyBackend _backend;
    private bool _isSubclassed;
    private long _pressGeneration;
    private Timer? _failsafeTimer;

    public event EventHandler? HotKeyPressed;

    public event EventHandler? HotKeyReleased;

    [StructLayout(LayoutKind.Sequential)]
    private struct RawInputDevice
    {
        public ushort UsagePage;
        public ushort Usage;
        public uint Flags;
        public nint Target;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RawInputHeader
    {
        public uint Type;
        public uint Size;
        public nint Device;
        public nuint WParam;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RawKeyboard
    {
        public ushort MakeCode;
        public ushort Flags;
        public ushort Reserved;
        public ushort VKey;
        public uint Message;
        public uint ExtraInformation;
    }

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool RegisterRawInputDevices(
        RawInputDevice* pRawInputDevices,
        uint uiNumDevices,
        uint cbSize);

    [LibraryImport("user32.dll")]
    private static unsafe partial uint GetRawInputData(
        nint hRawInput,
        uint uiCommand,
        void* pData,
        uint* pcbSize,
        uint cbSizeHeader);

    [LibraryImport("user32.dll")]
    private static partial uint MapVirtualKeyW(uint uCode, uint uMapType);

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
                return _backend != Win32HotKeyBackend.None;
            }
        }
    }

    public Win32HotKeyBackend ActiveBackend
    {
        get
        {
            lock (_sync)
            {
                return _backend;
            }
        }
    }

    public bool IsHotKeyDown
    {
        get
        {
            lock (_sync)
            {
                return _stateMachine.IsActive;
            }
        }
    }

    public PttReleaseReason LastReleaseReason
    {
        get
        {
            lock (_sync)
            {
                return _stateMachine.LastReleaseReason;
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

        var selfRef = new WeakReference<Win32HotKeyService>(this);
        bool registered = false;
        lock (_sync)
        {
            if (!TryClaimHwnd(hwnd, selfRef))
            {
                return false;
            }

            bool subclassed = false;
            try
            {
                subclassed = SetWindowSubclass(hwnd, &SubclassCallback, SubclassId, 0);
                if (!subclassed)
                {
                    return false;
                }

                Win32HotKeyBackend backend = Win32HotKeyBackend.None;
                var rawDevice = new RawInputDevice
                {
                    UsagePage = HidUsagePageGeneric,
                    Usage = HidUsageGenericKeyboard,
                    Flags = RidevInputSink,
                    Target = hwnd,
                };
                if (RegisterRawInputDevices(&rawDevice, 1, (uint)sizeof(RawInputDevice)))
                {
                    backend = Win32HotKeyBackend.RawInput;
                }
                else if (RegisterHotKey(hwnd, DefaultHotKeyId, config.Modifiers, config.VirtualKey))
                {
                    backend = Win32HotKeyBackend.RegisterHotKeyFallback;
                }

                if (backend == Win32HotKeyBackend.None)
                {
                    return false;
                }

                _hwnd = hwnd;
                _selfRef = selfRef;
                _config = config;
                _backend = backend;
                _isSubclassed = true;
                _stateMachine.Configure(config);
                registered = true;
            }
            finally
            {
                if (!registered)
                {
                    if (subclassed)
                    {
                        RemoveWindowSubclass(hwnd, &SubclassCallback, SubclassId);
                    }

                    ActiveInstances.TryRemove(
                        new KeyValuePair<nint, WeakReference<Win32HotKeyService>>(hwnd, selfRef));
                }
            }
        }

        return registered;
    }

    /// <summary>
    /// Forces PTT release immediately if currently active (e.g. on disconnect,
    /// focus-loss fallback, mode switch, or window teardown).
    /// </summary>
    public void ForceRelease(PttReleaseReason reason = PttReleaseReason.Disconnected)
    {
        bool released;
        Timer? timer = null;

        lock (_sync)
        {
            released = _stateMachine.ForceRelease(reason) == PttTransition.Released;
            if (released)
            {
                _pressGeneration++;
                timer = _failsafeTimer;
                _failsafeTimer = null;
            }
        }

        timer?.Dispose();
        if (released)
        {
            HotKeyReleased?.Invoke(this, EventArgs.Empty);
        }
    }

    public unsafe void Unregister()
    {
        bool wasDown;
        Timer? timer;

        lock (_sync)
        {
            nint hwnd = _hwnd;
            WeakReference<Win32HotKeyService>? selfRef = _selfRef;
            Win32HotKeyBackend backend = _backend;
            bool wasSubclassed = _isSubclassed;
            wasDown = _stateMachine.ForceRelease(PttReleaseReason.Teardown) == PttTransition.Released;
            timer = _failsafeTimer;

            _hwnd = nint.Zero;
            _selfRef = null;
            _config = null;
            _backend = Win32HotKeyBackend.None;
            _isSubclassed = false;
            _pressGeneration++;
            _failsafeTimer = null;
            _stateMachine.Configure(null);

            if (hwnd != nint.Zero)
            {
                if (wasSubclassed)
                {
                    RemoveWindowSubclass(hwnd, &SubclassCallback, SubclassId);
                }

                if (backend == Win32HotKeyBackend.RawInput)
                {
                    var removeDevice = new RawInputDevice
                    {
                        UsagePage = HidUsagePageGeneric,
                        Usage = HidUsageGenericKeyboard,
                        Flags = RidevRemove,
                        Target = nint.Zero,
                    };
                    RegisterRawInputDevices(&removeDevice, 1, (uint)sizeof(RawInputDevice));
                }
                else if (backend == Win32HotKeyBackend.RegisterHotKeyFallback)
                {
                    UnregisterHotKey(hwnd, DefaultHotKeyId);
                }

                if (selfRef is not null)
                {
                    ActiveInstances.TryRemove(
                        new KeyValuePair<nint, WeakReference<Win32HotKeyService>>(hwnd, selfRef));
                }
            }
        }

        timer?.Dispose();

        if (wasDown)
        {
            HotKeyReleased?.Invoke(this, EventArgs.Empty);
        }
    }

    public void Dispose() => Unregister();

    private static bool TryClaimHwnd(nint hwnd, WeakReference<Win32HotKeyService> selfRef)
    {
        while (true)
        {
            if (ActiveInstances.TryAdd(hwnd, selfRef))
            {
                return true;
            }

            if (!ActiveInstances.TryGetValue(hwnd, out WeakReference<Win32HotKeyService>? existing))
            {
                continue;
            }

            if (existing.TryGetTarget(out _))
            {
                return false;
            }

            // Reclaim stale entry left behind by a garbage-collected instance.
            ActiveInstances.TryRemove(
                new KeyValuePair<nint, WeakReference<Win32HotKeyService>>(hwnd, existing));
        }
    }

    private unsafe void OnWmInput(nint hRawInput)
    {
        uint headerSize = (uint)sizeof(RawInputHeader);
        uint size = 0;
        if (GetRawInputData(hRawInput, RidInput, null, &size, headerSize) == uint.MaxValue
            || size < headerSize + (uint)sizeof(RawKeyboard))
        {
            return;
        }

        byte* stackBuffer = stackalloc byte[64];
        byte[]? heapBuffer = null;
        RawKeyboard keyboard;
        uint type;

        try
        {
            if (size <= 64)
            {
                if (GetRawInputData(hRawInput, RidInput, stackBuffer, &size, headerSize) != size)
                {
                    return;
                }

                type = ((RawInputHeader*)stackBuffer)->Type;
                keyboard = *(RawKeyboard*)(stackBuffer + headerSize);
            }
            else
            {
                heapBuffer = new byte[size];
                fixed (byte* heapPtr = heapBuffer)
                {
                    if (GetRawInputData(hRawInput, RidInput, heapPtr, &size, headerSize) != size)
                    {
                        return;
                    }

                    type = ((RawInputHeader*)heapPtr)->Type;
                    keyboard = *(RawKeyboard*)(heapPtr + headerSize);
                }
            }
        }
        catch
        {
            return;
        }

        if (type != RimTypeKeyboard || keyboard.MakeCode == KeyboardOverrunMakeCode || keyboard.VKey == 0)
        {
            return;
        }

        uint virtualKey = NormalizeVirtualKey(keyboard.VKey, keyboard.MakeCode, keyboard.Flags);
        bool isKeyDown = (keyboard.Flags & RiKeyBreak) == 0;

        bool syncModifiers = false;
        lock (_sync)
        {
            if (_backend != Win32HotKeyBackend.RawInput || _config is null)
            {
                return;
            }

            syncModifiers = isKeyDown && !_stateMachine.IsActive && virtualKey == _config.VirtualKey;
        }

        bool altDown = false;
        bool ctrlDown = false;
        bool shiftDown = false;
        bool winDown = false;
        if (syncModifiers)
        {
            altDown = IsKeyDownAsync((int)PttHotkeyStateMachine.VkMenu);
            ctrlDown = IsKeyDownAsync((int)PttHotkeyStateMachine.VkControl);
            shiftDown = IsKeyDownAsync((int)PttHotkeyStateMachine.VkShift);
            winDown = IsKeyDownAsync((int)PttHotkeyStateMachine.VkLWin)
                || IsKeyDownAsync((int)PttHotkeyStateMachine.VkRWin);
        }

        PttTransition transition;
        Timer? timerToDispose = null;
        lock (_sync)
        {
            if (_backend != Win32HotKeyBackend.RawInput || _config is null)
            {
                return;
            }

            if (syncModifiers)
            {
                _stateMachine.SyncModifiers(altDown, ctrlDown, shiftDown, winDown);
            }

            transition = _stateMachine.HandleKeyEvent(virtualKey, isKeyDown, DateTimeOffset.UtcNow);
            if (transition == PttTransition.Pressed)
            {
                long generation = ++_pressGeneration;
                timerToDispose = _failsafeTimer;
                _failsafeTimer = new Timer(PollFailsafe, generation, RawInputFailsafeInterval, RawInputFailsafeInterval);
            }
            else if (transition == PttTransition.Released)
            {
                _pressGeneration++;
                timerToDispose = _failsafeTimer;
                _failsafeTimer = null;
            }
        }

        timerToDispose?.Dispose();
        RaiseTransition(transition);
    }

    private void OnWmHotKey()
    {
        PttTransition transition;
        Timer? oldTimer = null;
        lock (_sync)
        {
            if (_backend != Win32HotKeyBackend.RegisterHotKeyFallback)
            {
                return;
            }

            transition = _stateMachine.ActivateFromFallback(DateTimeOffset.UtcNow);
            if (transition == PttTransition.Pressed)
            {
                long generation = ++_pressGeneration;
                oldTimer = _failsafeTimer;
                _failsafeTimer = new Timer(
                    PollFailsafe,
                    generation,
                    FallbackReleasePollInterval,
                    FallbackReleasePollInterval);
            }
        }

        oldTimer?.Dispose();
        RaiseTransition(transition);
    }

    private void PollFailsafe(object? state)
    {
        if (state is not long generation)
        {
            return;
        }

        GlobalHotkeyConfig? config;
        lock (_sync)
        {
            if (generation != _pressGeneration || !_stateMachine.IsActive || _config is null)
            {
                return;
            }

            config = _config;
        }

        bool primaryDown = IsVirtualKeyPhysicallyDown(config.VirtualKey);
        bool modifiersDown = AreRequiredModifiersPhysicallyDown(config.Modifiers);

        PttTransition transition;
        Timer? timer = null;
        lock (_sync)
        {
            if (generation != _pressGeneration || !_stateMachine.IsActive)
            {
                return;
            }

            transition = _stateMachine.EvaluateFailsafe(
                DateTimeOffset.UtcNow,
                primaryDown,
                modifiersDown);
            if (transition == PttTransition.Released)
            {
                _pressGeneration++;
                timer = _failsafeTimer;
                _failsafeTimer = null;
            }
        }

        timer?.Dispose();
        RaiseTransition(transition);
    }

    private void RaiseTransition(PttTransition transition)
    {
        if (transition == PttTransition.Pressed)
        {
            HotKeyPressed?.Invoke(this, EventArgs.Empty);
        }
        else if (transition == PttTransition.Released)
        {
            HotKeyReleased?.Invoke(this, EventArgs.Empty);
        }
    }

    private static uint NormalizeVirtualKey(uint vKey, ushort makeCode, ushort flags)
    {
        bool isE0 = (flags & RiKeyE0) != 0;
        return vKey switch
        {
            PttHotkeyStateMachine.VkShift => MapShiftVirtualKey(makeCode),
            PttHotkeyStateMachine.VkControl => isE0
                ? PttHotkeyStateMachine.VkRControl
                : PttHotkeyStateMachine.VkLControl,
            PttHotkeyStateMachine.VkMenu => isE0
                ? PttHotkeyStateMachine.VkRMenu
                : PttHotkeyStateMachine.VkLMenu,
            _ => vKey,
        };
    }

    private static uint MapShiftVirtualKey(ushort makeCode)
    {
        uint mapped = MapVirtualKeyW(makeCode, MapVkVscToVkEx);
        return mapped is PttHotkeyStateMachine.VkLShift or PttHotkeyStateMachine.VkRShift
            ? mapped
            : PttHotkeyStateMachine.VkShift;
    }

    private static bool IsKeyDownAsync(int virtualKey) => (GetAsyncKeyState(virtualKey) & KeyDownMask) != 0;

    private static bool IsVirtualKeyPhysicallyDown(uint virtualKey) =>
        virtualKey switch
        {
            PttHotkeyStateMachine.VkShift => IsKeyDownAsync((int)PttHotkeyStateMachine.VkLShift)
                || IsKeyDownAsync((int)PttHotkeyStateMachine.VkRShift)
                || IsKeyDownAsync((int)PttHotkeyStateMachine.VkShift),
            PttHotkeyStateMachine.VkControl => IsKeyDownAsync((int)PttHotkeyStateMachine.VkLControl)
                || IsKeyDownAsync((int)PttHotkeyStateMachine.VkRControl)
                || IsKeyDownAsync((int)PttHotkeyStateMachine.VkControl),
            PttHotkeyStateMachine.VkMenu => IsKeyDownAsync((int)PttHotkeyStateMachine.VkLMenu)
                || IsKeyDownAsync((int)PttHotkeyStateMachine.VkRMenu)
                || IsKeyDownAsync((int)PttHotkeyStateMachine.VkMenu),
            _ => IsKeyDownAsync((int)virtualKey),
        };

    private static bool AreRequiredModifiersPhysicallyDown(uint configuredModifiers)
    {
        uint required = PttHotkeyStateMachine.NormalizeModifiers(configuredModifiers);
        if ((required & GlobalHotkeyConfig.ModAlt) != 0
            && !IsVirtualKeyPhysicallyDown(PttHotkeyStateMachine.VkMenu))
        {
            return false;
        }

        if ((required & GlobalHotkeyConfig.ModControl) != 0
            && !IsVirtualKeyPhysicallyDown(PttHotkeyStateMachine.VkControl))
        {
            return false;
        }

        if ((required & GlobalHotkeyConfig.ModShift) != 0
            && !IsVirtualKeyPhysicallyDown(PttHotkeyStateMachine.VkShift))
        {
            return false;
        }

        if ((required & GlobalHotkeyConfig.ModWin) != 0
            && !IsKeyDownAsync((int)PttHotkeyStateMachine.VkLWin)
            && !IsKeyDownAsync((int)PttHotkeyStateMachine.VkRWin))
        {
            return false;
        }

        return true;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static unsafe nint SubclassCallback(
        nint hWnd,
        uint uMsg,
        nuint wParam,
        nint lParam,
        nuint uIdSubclass,
        nuint dwRefData)
    {
        try
        {
            if (uMsg == WmInput)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32HotKeyService>? weakRef)
                    && weakRef.TryGetTarget(out Win32HotKeyService? service))
                {
                    service.OnWmInput(lParam);
                }

                return DefSubclassProc(hWnd, uMsg, wParam, lParam);
            }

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
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32HotKeyService>? weakRef))
                {
                    if (weakRef.TryGetTarget(out Win32HotKeyService? service))
                    {
                        service.Unregister();
                    }
                    else
                    {
                        ActiveInstances.TryRemove(
                            new KeyValuePair<nint, WeakReference<Win32HotKeyService>>(hWnd, weakRef));
                        RemoveWindowSubclass(hWnd, &SubclassCallback, SubclassId);
                    }
                }
                else
                {
                    RemoveWindowSubclass(hWnd, &SubclassCallback, SubclassId);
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
