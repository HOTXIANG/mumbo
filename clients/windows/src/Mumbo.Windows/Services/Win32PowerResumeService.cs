using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Mumbo.Windows.Services;

/// <summary>
/// Zero-dependency Win32 window subclass listener that raises <see cref="Resumed"/>
/// when Windows resumes from sleep/hibernation (<c>WM_POWERBROADCAST</c>).
/// Follows the same <c>SetWindowSubclass</c> safety pattern as <see cref="Win32HotKeyService"/>
/// so <c>Mumbo.Windows.csproj</c> requires zero additional NuGet packages.
/// </summary>
public sealed partial class Win32PowerResumeService : IDisposable
{
    private const nuint SubclassId = 0x4D5502;
    private const uint WmPowerBroadcast = 0x0218;
    private const uint WmNcDestroy = 0x0082;
    private const nuint PbtApmResumeCritical = 0x0006;
    private const nuint PbtApmResumeSuspend = 0x0007;
    private const nuint PbtApmResumeAutomatic = 0x0012;

    private static readonly ConcurrentDictionary<nint, WeakReference<Win32PowerResumeService>> ActiveInstances = new();

    private readonly object _sync = new();
    private nint _hwnd;
    private WeakReference<Win32PowerResumeService>? _selfRef;
    private bool _isSubclassed;

    public event EventHandler? Resumed;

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

    public unsafe bool Register(nint hwnd)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        Unregister();

        var selfRef = new WeakReference<Win32PowerResumeService>(this);
        lock (_sync)
        {
            if (!TryClaimHwnd(hwnd, selfRef))
            {
                return false;
            }

            bool subclassed = SetWindowSubclass(hwnd, &SubclassCallback, SubclassId, 0);
            if (!subclassed)
            {
                ActiveInstances.TryRemove(
                    new KeyValuePair<nint, WeakReference<Win32PowerResumeService>>(hwnd, selfRef));
                return false;
            }

            _hwnd = hwnd;
            _selfRef = selfRef;
            _isSubclassed = true;
            return true;
        }
    }

    public unsafe void Unregister()
    {
        lock (_sync)
        {
            nint hwnd = _hwnd;
            WeakReference<Win32PowerResumeService>? selfRef = _selfRef;
            bool wasSubclassed = _isSubclassed;

            _hwnd = nint.Zero;
            _selfRef = null;
            _isSubclassed = false;

            if (hwnd != nint.Zero)
            {
                if (wasSubclassed)
                {
                    RemoveWindowSubclass(hwnd, &SubclassCallback, SubclassId);
                }

                if (selfRef is not null)
                {
                    ActiveInstances.TryRemove(
                        new KeyValuePair<nint, WeakReference<Win32PowerResumeService>>(hwnd, selfRef));
                }
            }
        }
    }

    public void Dispose() => Unregister();

    private void OnPowerResume() => Resumed?.Invoke(this, EventArgs.Empty);

    private static bool TryClaimHwnd(nint hwnd, WeakReference<Win32PowerResumeService> selfRef)
    {
        while (true)
        {
            if (ActiveInstances.TryAdd(hwnd, selfRef))
            {
                return true;
            }

            if (!ActiveInstances.TryGetValue(hwnd, out WeakReference<Win32PowerResumeService>? existing))
            {
                continue;
            }

            if (existing.TryGetTarget(out _))
            {
                return false;
            }

            ActiveInstances.TryRemove(
                new KeyValuePair<nint, WeakReference<Win32PowerResumeService>>(hwnd, existing));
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
            if (uMsg == WmPowerBroadcast
                && wParam is PbtApmResumeAutomatic or PbtApmResumeSuspend or PbtApmResumeCritical)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32PowerResumeService>? weakRef)
                    && weakRef.TryGetTarget(out Win32PowerResumeService? service))
                {
                    service.OnPowerResume();
                }
            }
            else if (uMsg == WmNcDestroy)
            {
                if (ActiveInstances.TryGetValue(hWnd, out WeakReference<Win32PowerResumeService>? weakRef))
                {
                    if (weakRef.TryGetTarget(out Win32PowerResumeService? service))
                    {
                        service.Unregister();
                    }
                    else
                    {
                        ActiveInstances.TryRemove(
                            new KeyValuePair<nint, WeakReference<Win32PowerResumeService>>(hWnd, weakRef));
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
