using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Zero-dependency native Win32 system tray controller backed by <c>Shell_NotifyIconW</c>
/// and <c>comctl32.dll</c> window subclassing (subclass ID <c>0x4D5503</c>, disjoint from
/// <see cref="Win32HotKeyService"/>'s <c>0x4D5501</c> and <see cref="Win32PowerResumeService"/>'s
/// <c>0x4D5502</c>).
/// </summary>
public sealed partial class Win32TrayIconService : IDisposable
{
    private const nuint SubclassId = 0x4D5503;
    private const uint TrayIconId = 0x4D5503;
    private const uint WmTrayCallback = 0x84D5; // WM_APP + 0x4D5

    private const uint WmNull = 0x0000;
    private const uint WmSettingChange = 0x001A;
    private const uint WmNcDestroy = 0x0082;
    private const uint WmDpiChanged = 0x02E0;
    private const uint WmLButtonUp = 0x0202;
    private const uint WmLButtonDblClk = 0x0203;
    private const uint WmRButtonUp = 0x0205;
    private const uint WmContextMenu = 0x007B;
    private const uint NinSelect = 0x0400;
    private const uint NinKeySelect = 0x0401;

    private const uint NimAdd = 0x00000000;
    private const uint NimModify = 0x00000001;
    private const uint NimDelete = 0x00000002;
    private const uint NifMessage = 0x00000001;
    private const uint NifIcon = 0x00000002;
    private const uint NifTip = 0x00000004;

    private const uint MiimState = 0x00000001;
    private const uint MiimId = 0x00000002;
    private const uint MiimString = 0x00000040;
    private const uint MiimFType = 0x00000100;
    private const uint MftString = 0x00000000;
    private const uint MftSeparator = 0x00000800;
    private const uint MfsEnabled = 0x00000000;
    private const uint MfsDisabled = 0x00000003;
    private const uint MfsChecked = 0x00000008;
    private const uint MfsDefault = 0x00001000;

    private const uint TpmLeftAlign = 0x0000;
    private const uint TpmRightButton = 0x0002;
    private const uint TpmBottomAlign = 0x0020;
    private const uint TpmNoNotify = 0x0080;
    private const uint TpmReturnCmd = 0x0100;

    private const uint MenuCmdStatusHeader = 100;
    private const uint MenuCmdShow = 101;
    private const uint MenuCmdToggleMute = 102;
    private const uint MenuCmdToggleDeafen = 103;
    private const uint MenuCmdLeaveChannel = 104;
    private const uint MenuCmdDisconnect = 105;
    private const uint MenuCmdSettings = 106;
    private const uint MenuCmdQuit = 107;

    private static readonly ConcurrentDictionary<nint, WeakReference<Win32TrayIconService>> ActiveInstances = new();
    private static readonly uint TaskbarCreatedMessage = RegisterWindowMessageW("TaskbarCreated");

    private readonly object _sync = new();
    private readonly Win32TrayIconRenderer _renderer = new();
    private nint _hwnd;
    private WeakReference<Win32TrayIconService>? _selfRef;
    private bool _isSubclassed;
    private bool _isIconAdded;
    private bool _hasSnapshot;
    private TrayMenuSnapshot _lastSnapshot;
    private uint _lastDpi;
    private bool _lastIsLightTaskbar;
    private bool _lastHighContrast;
    private nint _activeMenu;
    private bool _isMenuOpen;

    public event EventHandler? RestoreRequested;

    public event EventHandler<TrayMenuAction>? ActionInvoked;

    [StructLayout(LayoutKind.Sequential)]
    private struct Point
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct NotifyIconDataW
    {
        public uint cbSize;
        public nint hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public nint hIcon;
        public fixed char szTip[128];
        public uint dwState;
        public uint dwStateMask;
        public fixed char szInfo[256];
        public uint uTimeoutOrVersion;
        public fixed char szInfoTitle[64];
        public uint dwInfoFlags;
        public Guid guidItem;
        public nint hBalloonIcon;
    }

    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct MenuItemInfoW
    {
        public uint cbSize;
        public uint fMask;
        public uint fType;
        public uint fState;
        public uint wID;
        public nint hSubMenu;
        public nint hbmpChecked;
        public nint hbmpUnchecked;
        public nuint dwItemData;
        public char* dwTypeData;
        public uint cch;
        public nint hbmpItem;
    }

    [LibraryImport("shell32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool Shell_NotifyIconW(uint dwMessage, NotifyIconDataW* lpData);

    [LibraryImport("user32.dll", StringMarshalling = StringMarshalling.Utf16)]
    private static partial uint RegisterWindowMessageW(string lpString);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static partial nint CreatePopupMenu();

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DestroyMenu(nint hMenu);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool InsertMenuItemW(
        nint hmenu,
        uint item,
        [MarshalAs(UnmanagedType.Bool)] bool fByPosition,
        MenuItemInfoW* lpmi);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool SetMenuItemInfoW(
        nint hmenu,
        uint item,
        [MarshalAs(UnmanagedType.Bool)] bool fByPosition,
        MenuItemInfoW* lpmii);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static partial int TrackPopupMenuEx(
        nint hmenu,
        uint fuFlags,
        int x,
        int y,
        nint hwnd,
        nint lptpm);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool GetCursorPos(Point* lpPoint);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(nint hWnd);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PostMessageW(nint hWnd, uint msg, nuint wParam, nint lParam);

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
                return _isSubclassed && _isIconAdded;
            }
        }
    }

    public unsafe bool Register(nint hwnd, TrayMenuSnapshot initialSnapshot)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        Unregister();

        var selfRef = new WeakReference<Win32TrayIconService>(this);
        uint dpi = Win32TrayIconRenderer.ResolveDpiForWindow(hwnd);
        bool isLightTaskbar = Win32TrayIconRenderer.ReadSystemUsesLightTheme();
        bool highContrast = Win32TrayIconRenderer.ReadHighContrastEnabled();

        bool subclassed = false;
        bool added = false;
        lock (_sync)
        {
            if (!TryClaimHwnd(hwnd, selfRef))
            {
                return false;
            }

            try
            {
                subclassed = SetWindowSubclass(hwnd, &SubclassCallback, SubclassId, 0);
                if (!subclassed)
                {
                    return false;
                }

                nint hIcon = _renderer.GetIcon(
                    initialSnapshot.Status,
                    dpi,
                    isLightTaskbar,
                    highContrast,
                    out _);
                if (hIcon == nint.Zero)
                {
                    return false;
                }

                added = SendNotifyIcon(hwnd, NimAdd, hIcon, initialSnapshot.Tooltip);
                if (!added)
                {
                    return false;
                }

                _hwnd = hwnd;
                _selfRef = selfRef;
                _isSubclassed = true;
                _isIconAdded = true;
                _hasSnapshot = true;
                _lastSnapshot = initialSnapshot;
                _lastDpi = dpi;
                _lastIsLightTaskbar = isLightTaskbar;
                _lastHighContrast = highContrast;
                return true;
            }
            finally
            {
                _renderer.FlushRetiredIcons();
                if (!added)
                {
                    if (subclassed)
                    {
                        RemoveWindowSubclass(hwnd, &SubclassCallback, SubclassId);
                    }

                    ActiveInstances.TryRemove(
                        new KeyValuePair<nint, WeakReference<Win32TrayIconService>>(hwnd, selfRef));
                }
            }
        }
    }

    /// <summary>
    /// Updates the tray icon silhouette, tooltip, and any open context menu in place,
    /// deduplicating strictly on <see cref="TrayMenuSnapshot"/> value equality.
    /// </summary>
    public void UpdateStatus(TrayMenuSnapshot snapshot)
    {
        nint hwnd;
        bool isIconAdded;
        bool needIconModify;
        uint dpi;
        bool isLightTaskbar;
        bool highContrast;
        nint activeMenu;

        lock (_sync)
        {
            if (_hasSnapshot && _lastSnapshot == snapshot)
            {
                return;
            }

            needIconModify = !_hasSnapshot || !_lastSnapshot.EqualsVisualState(snapshot);
            _lastSnapshot = snapshot;
            _hasSnapshot = true;

            hwnd = _hwnd;
            isIconAdded = _isIconAdded;
            dpi = _lastDpi;
            isLightTaskbar = _lastIsLightTaskbar;
            highContrast = _lastHighContrast;
            activeMenu = _activeMenu;
        }

        if (hwnd == nint.Zero)
        {
            return;
        }

        if (needIconModify && isIconAdded)
        {
            try
            {
                nint hIcon = _renderer.GetIcon(snapshot.Status, dpi, isLightTaskbar, highContrast, out _);
                if (hIcon != nint.Zero)
                {
                    SendNotifyIcon(hwnd, NimModify, hIcon, snapshot.Tooltip);
                }
            }
            finally
            {
                _renderer.FlushRetiredIcons();
            }
        }

        if (activeMenu != nint.Zero)
        {
            UpdateMenuItemsInPlace(activeMenu, in snapshot);
        }
    }

    public unsafe void Unregister()
    {
        nint hwnd;
        WeakReference<Win32TrayIconService>? selfRef;
        bool wasSubclassed;
        bool wasIconAdded;

        lock (_sync)
        {
            hwnd = _hwnd;
            selfRef = _selfRef;
            wasSubclassed = _isSubclassed;
            wasIconAdded = _isIconAdded;

            _hwnd = nint.Zero;
            _selfRef = null;
            _isSubclassed = false;
            _isIconAdded = false;
            _hasSnapshot = false;
            _activeMenu = nint.Zero;
        }

        if (hwnd != nint.Zero)
        {
            if (wasSubclassed)
            {
                RemoveWindowSubclass(hwnd, &SubclassCallback, SubclassId);
            }

            if (wasIconAdded)
            {
                var nid = new NotifyIconDataW
                {
                    cbSize = (uint)sizeof(NotifyIconDataW),
                    hWnd = hwnd,
                    uID = TrayIconId,
                };
                Shell_NotifyIconW(NimDelete, &nid);
            }

            if (selfRef is not null)
            {
                ActiveInstances.TryRemove(
                    new KeyValuePair<nint, WeakReference<Win32TrayIconService>>(hwnd, selfRef));
            }
        }

        _renderer.FlushRetiredIcons();
    }

    public void Dispose()
    {
        Unregister();
        _renderer.Dispose();
    }

    private void OnTaskbarCreated(nint hWnd)
    {
        TrayMenuSnapshot snapshot;
        uint dpi;
        bool isLightTaskbar;
        bool highContrast;

        lock (_sync)
        {
            if (_hwnd != hWnd || !_isSubclassed || !_hasSnapshot)
            {
                return;
            }

            snapshot = _lastSnapshot;
            dpi = Win32TrayIconRenderer.ResolveDpiForWindow(hWnd);
            isLightTaskbar = Win32TrayIconRenderer.ReadSystemUsesLightTheme();
            highContrast = Win32TrayIconRenderer.ReadHighContrastEnabled();
            _lastDpi = dpi;
            _lastIsLightTaskbar = isLightTaskbar;
            _lastHighContrast = highContrast;
        }

        bool readded = false;
        try
        {
            nint hIcon = _renderer.GetIcon(snapshot.Status, dpi, isLightTaskbar, highContrast, out _);
            if (hIcon != nint.Zero)
            {
                readded = SendNotifyIcon(hWnd, NimAdd, hIcon, snapshot.Tooltip);
            }
        }
        finally
        {
            _renderer.FlushRetiredIcons();
        }

        lock (_sync)
        {
            if (_hwnd == hWnd)
            {
                _isIconAdded = readded;
            }
        }
    }

    private void OnDpiOrAppearanceChanged(nint hWnd, uint explicitDpi)
    {
        TrayMenuSnapshot snapshot;
        uint nextDpi;
        bool nextIsLightTaskbar;
        bool nextHighContrast;
        bool isIconAdded;

        lock (_sync)
        {
            if (_hwnd != hWnd || !_isSubclassed || !_hasSnapshot)
            {
                return;
            }

            nextDpi = explicitDpi > 0 ? explicitDpi : Win32TrayIconRenderer.ResolveDpiForWindow(hWnd);
            nextIsLightTaskbar = Win32TrayIconRenderer.ReadSystemUsesLightTheme();
            nextHighContrast = Win32TrayIconRenderer.ReadHighContrastEnabled();

            if (nextDpi == _lastDpi
                && nextIsLightTaskbar == _lastIsLightTaskbar
                && nextHighContrast == _lastHighContrast)
            {
                return;
            }

            _lastDpi = nextDpi;
            _lastIsLightTaskbar = nextIsLightTaskbar;
            _lastHighContrast = nextHighContrast;
            snapshot = _lastSnapshot;
            isIconAdded = _isIconAdded;
        }

        if (!isIconAdded)
        {
            return;
        }

        try
        {
            nint hIcon = _renderer.GetIcon(
                snapshot.Status,
                nextDpi,
                nextIsLightTaskbar,
                nextHighContrast,
                out bool cacheRebuilt);
            if (cacheRebuilt && hIcon != nint.Zero)
            {
                SendNotifyIcon(hWnd, NimModify, hIcon, snapshot.Tooltip);
            }
        }
        finally
        {
            _renderer.FlushRetiredIcons();
        }
    }

    private unsafe void ShowContextMenu(nint hWnd)
    {
        TrayMenuSnapshot snapshot;
        lock (_sync)
        {
            if (_isMenuOpen || !_hasSnapshot || _hwnd != hWnd)
            {
                return;
            }

            _isMenuOpen = true;
            snapshot = _lastSnapshot;
        }

        uint selectedCommand = 0;
        nint hMenu = nint.Zero;
        try
        {
            hMenu = CreatePopupMenu();
            if (hMenu == nint.Zero)
            {
                return;
            }

            uint position = 0;
            InsertStringItem(hMenu, position++, MenuCmdStatusHeader, snapshot.StatusHeader, MfsDisabled);
            InsertSeparator(hMenu, position++);
            InsertActionItem(hMenu, position++, MenuCmdShow, snapshot.ShowItem, isDefault: true);
            InsertSeparator(hMenu, position++);
            InsertActionItem(hMenu, position++, MenuCmdToggleMute, snapshot.MuteItem, isDefault: false);
            InsertActionItem(hMenu, position++, MenuCmdToggleDeafen, snapshot.DeafenItem, isDefault: false);
            InsertActionItem(hMenu, position++, MenuCmdLeaveChannel, snapshot.LeaveChannelItem, isDefault: false);
            InsertActionItem(hMenu, position++, MenuCmdDisconnect, snapshot.DisconnectItem, isDefault: false);
            InsertSeparator(hMenu, position++);
            InsertActionItem(hMenu, position++, MenuCmdSettings, snapshot.SettingsItem, isDefault: false);
            InsertSeparator(hMenu, position++);
            InsertActionItem(hMenu, position, MenuCmdQuit, snapshot.QuitItem, isDefault: false);

            lock (_sync)
            {
                _activeMenu = hMenu;
            }

            Point cursor;
            if (!GetCursorPos(&cursor))
            {
                return;
            }

            SetForegroundWindow(hWnd);
            int cmd = TrackPopupMenuEx(
                hMenu,
                TpmLeftAlign | TpmBottomAlign | TpmRightButton | TpmNoNotify | TpmReturnCmd,
                cursor.X,
                cursor.Y,
                hWnd,
                nint.Zero);
            PostMessageW(hWnd, WmNull, 0, 0);
            if (cmd > 0)
            {
                selectedCommand = (uint)cmd;
            }
        }
        finally
        {
            lock (_sync)
            {
                if (_activeMenu == hMenu)
                {
                    _activeMenu = nint.Zero;
                }

                _isMenuOpen = false;
            }

            if (hMenu != nint.Zero)
            {
                DestroyMenu(hMenu);
            }
        }

        if (selectedCommand != 0 && TryMapCommand(selectedCommand, out TrayMenuAction action))
        {
            ActionInvoked?.Invoke(this, action);
        }
    }

    private static bool TryMapCommand(uint commandId, out TrayMenuAction action)
    {
        switch (commandId)
        {
            case MenuCmdShow:
                action = TrayMenuAction.ShowMumbo;
                return true;
            case MenuCmdToggleMute:
                action = TrayMenuAction.ToggleMute;
                return true;
            case MenuCmdToggleDeafen:
                action = TrayMenuAction.ToggleDeafen;
                return true;
            case MenuCmdLeaveChannel:
                action = TrayMenuAction.LeaveChannel;
                return true;
            case MenuCmdDisconnect:
                action = TrayMenuAction.Disconnect;
                return true;
            case MenuCmdSettings:
                action = TrayMenuAction.Settings;
                return true;
            case MenuCmdQuit:
                action = TrayMenuAction.Quit;
                return true;
            default:
                action = default;
                return false;
        }
    }

    private static void UpdateMenuItemsInPlace(nint hMenu, in TrayMenuSnapshot snapshot)
    {
        UpdateStringItem(hMenu, MenuCmdStatusHeader, snapshot.StatusHeader, MfsDisabled);
        UpdateActionItem(hMenu, MenuCmdShow, snapshot.ShowItem, isDefault: true);
        UpdateActionItem(hMenu, MenuCmdToggleMute, snapshot.MuteItem, isDefault: false);
        UpdateActionItem(hMenu, MenuCmdToggleDeafen, snapshot.DeafenItem, isDefault: false);
        UpdateActionItem(hMenu, MenuCmdLeaveChannel, snapshot.LeaveChannelItem, isDefault: false);
        UpdateActionItem(hMenu, MenuCmdDisconnect, snapshot.DisconnectItem, isDefault: false);
        UpdateActionItem(hMenu, MenuCmdSettings, snapshot.SettingsItem, isDefault: false);
        UpdateActionItem(hMenu, MenuCmdQuit, snapshot.QuitItem, isDefault: false);
    }

    private static unsafe void InsertSeparator(nint hMenu, uint position)
    {
        var item = new MenuItemInfoW
        {
            cbSize = (uint)sizeof(MenuItemInfoW),
            fMask = MiimFType,
            fType = MftSeparator,
        };
        InsertMenuItemW(hMenu, position, fByPosition: true, &item);
    }

    private static void InsertActionItem(
        nint hMenu,
        uint position,
        uint commandId,
        TrayMenuItemState state,
        bool isDefault)
    {
        uint flags = BuildMenuFlags(in state, isDefault);
        InsertStringItem(hMenu, position, commandId, state.Label, flags);
    }

    private static unsafe void InsertStringItem(
        nint hMenu,
        uint position,
        uint commandId,
        string label,
        uint stateFlags)
    {
        fixed (char* textPtr = label)
        {
            var item = new MenuItemInfoW
            {
                cbSize = (uint)sizeof(MenuItemInfoW),
                fMask = MiimId | MiimFType | MiimState | MiimString,
                fType = MftString,
                fState = stateFlags,
                wID = commandId,
                dwTypeData = textPtr,
                cch = (uint)label.Length,
            };
            InsertMenuItemW(hMenu, position, fByPosition: true, &item);
        }
    }

    private static void UpdateActionItem(nint hMenu, uint commandId, TrayMenuItemState state, bool isDefault)
    {
        uint flags = BuildMenuFlags(in state, isDefault);
        UpdateStringItem(hMenu, commandId, state.Label, flags);
    }

    private static unsafe void UpdateStringItem(nint hMenu, uint commandId, string label, uint stateFlags)
    {
        fixed (char* textPtr = label)
        {
            var item = new MenuItemInfoW
            {
                cbSize = (uint)sizeof(MenuItemInfoW),
                fMask = MiimState | MiimString,
                fState = stateFlags,
                dwTypeData = textPtr,
                cch = (uint)label.Length,
            };
            SetMenuItemInfoW(hMenu, commandId, fByPosition: false, &item);
        }
    }

    private static uint BuildMenuFlags(in TrayMenuItemState state, bool isDefault)
    {
        uint flags = state.IsEnabled ? MfsEnabled : MfsDisabled;
        if (state.IsChecked)
        {
            flags |= MfsChecked;
        }

        if (isDefault)
        {
            flags |= MfsDefault;
        }

        return flags;
    }

    private static unsafe bool SendNotifyIcon(nint hwnd, uint message, nint hIcon, string tooltip)
    {
        var nid = new NotifyIconDataW
        {
            cbSize = (uint)sizeof(NotifyIconDataW),
            hWnd = hwnd,
            uID = TrayIconId,
            uFlags = NifMessage | NifIcon | NifTip,
            uCallbackMessage = WmTrayCallback,
            hIcon = hIcon,
        };
        CopyFixedString(nid.szTip, 128, tooltip);
        return Shell_NotifyIconW(message, &nid);
    }

    private static unsafe void CopyFixedString(char* destination, int capacity, string? value)
    {
        new Span<char>(destination, capacity).Clear();
        if (string.IsNullOrEmpty(value))
        {
            return;
        }

        int maxChars = capacity - 1;
        int copyLength = Math.Min(value.Length, maxChars);
        if (copyLength > 0 && copyLength < value.Length && char.IsHighSurrogate(value[copyLength - 1]))
        {
            copyLength--;
        }

        value.AsSpan(0, copyLength).CopyTo(new Span<char>(destination, copyLength));
    }

    private static bool TryClaimHwnd(nint hwnd, WeakReference<Win32TrayIconService> selfRef)
    {
        while (true)
        {
            if (ActiveInstances.TryAdd(hwnd, selfRef))
            {
                return true;
            }

            if (!ActiveInstances.TryGetValue(hwnd, out WeakReference<Win32TrayIconService>? existing))
            {
                continue;
            }

            if (existing.TryGetTarget(out _))
            {
                return false;
            }

            ActiveInstances.TryRemove(
                new KeyValuePair<nint, WeakReference<Win32TrayIconService>>(hwnd, existing));
        }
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
            if (uMsg == WmTrayCallback)
            {
                uint trayEvent = (uint)((long)lParam & 0xFFFF);
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32TrayIconService>? weakRef)
                    && weakRef.TryGetTarget(out Win32TrayIconService? service))
                {
                    if (trayEvent is WmLButtonUp or WmLButtonDblClk or NinSelect or NinKeySelect)
                    {
                        service.RestoreRequested?.Invoke(service, EventArgs.Empty);
                    }
                    else if (trayEvent is WmRButtonUp or WmContextMenu)
                    {
                        service.ShowContextMenu(hWnd);
                    }
                }

                return nint.Zero;
            }

            if (TaskbarCreatedMessage != 0 && uMsg == TaskbarCreatedMessage)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32TrayIconService>? weakRef)
                    && weakRef.TryGetTarget(out Win32TrayIconService? service))
                {
                    service.OnTaskbarCreated(hWnd);
                }
            }
            else if (uMsg == WmDpiChanged)
            {
                uint nextDpi = (uint)(wParam & 0xFFFF);
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32TrayIconService>? weakRef)
                    && weakRef.TryGetTarget(out Win32TrayIconService? service))
                {
                    service.OnDpiOrAppearanceChanged(hWnd, nextDpi);
                }
            }
            else if (uMsg == WmSettingChange)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32TrayIconService>? weakRef)
                    && weakRef.TryGetTarget(out Win32TrayIconService? service))
                {
                    service.OnDpiOrAppearanceChanged(hWnd, explicitDpi: 0);
                }
            }
            else if (uMsg == WmNcDestroy)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32TrayIconService>? weakRef))
                {
                    if (weakRef.TryGetTarget(out Win32TrayIconService? service))
                    {
                        service.Dispose();
                    }
                    else
                    {
                        ActiveInstances.TryRemove(
                            new KeyValuePair<nint, WeakReference<Win32TrayIconService>>(hWnd, weakRef));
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
