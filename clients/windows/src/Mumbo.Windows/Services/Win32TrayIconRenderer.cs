using System.Runtime.InteropServices;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Zero-dependency Win32 software rasterizer and DPI-aware <c>HICON</c> cache reproducing
/// the Apple benchmark 5-state NeoMumble glowing speaking person silhouette documented in
/// <c>docs/ui-reference/tray-speaking-indicator/README.md</c>.
/// </summary>
public sealed partial class Win32TrayIconRenderer : IDisposable
{
    private const float CanvasUnits = 22.0f;
    private const int DefaultDpi = 96;
    private const int MinIconPixels = 16;
    private const int MaxIconPixels = 128;

    private const int SmCxSmIcon = 49;
    private const int SmCySmIcon = 50;
    private const uint BiBitfields = 3;
    private const uint DibRgbColors = 0;
    private const uint LcsSRgb = 0x73524742;

    private const uint KeyRead = 0x20019;
    private const uint RegDword = 4;
    private const int ErrorSuccess = 0;
    private const uint SpiGetHighContrast = 0x0042;
    private const uint HcfHighContrastOn = 0x00000001;

    private const string PersonalizeSubKey = @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize";
    private const string SystemUsesLightThemeValue = "SystemUsesLightTheme";

    private static readonly nint HKeyCurrentUser = unchecked((int)0x80000001);

    private const int StateCount = 5;

    private readonly object _sync = new();
    private readonly List<nint> _retiredHandles = [];
    private nint[]? _cachedIcons;
    private CacheKey _cacheKey;
    private bool _disposed;

    private readonly record struct CacheKey(uint Dpi, bool IsLightTaskbar, bool HighContrast);

    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo
    {
        public int fIcon;
        public uint xHotspot;
        public uint yHotspot;
        public nint hbmMask;
        public nint hbmColor;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapV5Header
    {
        public uint bV5Size;
        public int bV5Width;
        public int bV5Height;
        public ushort bV5Planes;
        public ushort bV5BitCount;
        public uint bV5Compression;
        public uint bV5SizeImage;
        public int bV5XPelsPerMeter;
        public int bV5YPelsPerMeter;
        public uint bV5ClrUsed;
        public uint bV5ClrImportant;
        public uint bV5RedMask;
        public uint bV5GreenMask;
        public uint bV5BlueMask;
        public uint bV5AlphaMask;
        public uint bV5CSType;
        public int bV5EndpointsRedX;
        public int bV5EndpointsRedY;
        public int bV5EndpointsRedZ;
        public int bV5EndpointsGreenX;
        public int bV5EndpointsGreenY;
        public int bV5EndpointsGreenZ;
        public int bV5EndpointsBlueX;
        public int bV5EndpointsBlueY;
        public int bV5EndpointsBlueZ;
        public uint bV5GammaRed;
        public uint bV5GammaGreen;
        public uint bV5GammaBlue;
        public uint bV5Intent;
        public uint bV5ProfileData;
        public uint bV5ProfileSize;
        public uint bV5Reserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct HighContrastW
    {
        public uint cbSize;
        public uint dwFlags;
        public nint lpszDefaultScheme;
    }

    [LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(nint hwnd);

    [LibraryImport("user32.dll")]
    private static partial int GetSystemMetricsForDpi(int nIndex, uint dpi);

    [LibraryImport("user32.dll")]
    private static partial int GetSystemMetrics(int nIndex);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static unsafe partial nint CreateIconIndirect(IconInfo* piconinfo);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DestroyIcon(nint hIcon);

    [LibraryImport("user32.dll")]
    private static partial nint GetDC(nint hWnd);

    [LibraryImport("user32.dll")]
    private static partial int ReleaseDC(nint hWnd, nint hDC);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool SystemParametersInfoW(
        uint uiAction,
        uint uiParam,
        void* pvParam,
        uint fWinIni);

    [LibraryImport("gdi32.dll", SetLastError = true)]
    private static unsafe partial nint CreateDIBSection(
        nint hdc,
        BitmapV5Header* pbmi,
        uint usage,
        out void* ppvBits,
        nint hSection,
        uint offset);

    [LibraryImport("gdi32.dll", SetLastError = true)]
    private static unsafe partial nint CreateBitmap(
        int nWidth,
        int nHeight,
        uint nPlanes,
        uint nBitCount,
        void* lpBits);

    [LibraryImport("gdi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DeleteObject(nint ho);

    [LibraryImport("advapi32.dll", StringMarshalling = StringMarshalling.Utf16)]
    private static partial int RegOpenKeyExW(
        nint hKey,
        string lpSubKey,
        uint ulOptions,
        uint samDesired,
        out nint phkResult);

    [LibraryImport("advapi32.dll", StringMarshalling = StringMarshalling.Utf16)]
    private static unsafe partial int RegQueryValueExW(
        nint hKey,
        string lpValueName,
        nint lpReserved,
        uint* lpType,
        void* lpData,
        uint* lpcbData);

    [LibraryImport("advapi32.dll")]
    private static partial int RegCloseKey(nint hKey);

    public static uint ResolveDpiForWindow(nint hwnd)
    {
        if (hwnd != nint.Zero)
        {
            uint dpi = GetDpiForWindow(hwnd);
            if (dpi > 0)
            {
                return dpi;
            }
        }

        return DefaultDpi;
    }

    public static int ResolveTrayIconSizePixels(uint dpi)
    {
        uint effectiveDpi = dpi > 0 ? dpi : DefaultDpi;
        int width = GetSystemMetricsForDpi(SmCxSmIcon, effectiveDpi);
        int height = GetSystemMetricsForDpi(SmCySmIcon, effectiveDpi);
        if (width <= 0 || height <= 0)
        {
            width = GetSystemMetrics(SmCxSmIcon);
            height = GetSystemMetrics(SmCySmIcon);
        }

        int size = Math.Max(width, height);
        if (size <= 0)
        {
            size = (int)Math.Round(16.0 * effectiveDpi / DefaultDpi);
        }

        return Math.Clamp(size, MinIconPixels, MaxIconPixels);
    }

    public static unsafe bool ReadSystemUsesLightTheme()
    {
        nint key = nint.Zero;
        try
        {
            if (RegOpenKeyExW(HKeyCurrentUser, PersonalizeSubKey, 0, KeyRead, out key) != ErrorSuccess
                || key == nint.Zero)
            {
                return false;
            }

            uint valueType = 0;
            uint data = 0;
            uint dataSize = sizeof(uint);
            if (RegQueryValueExW(key, SystemUsesLightThemeValue, nint.Zero, &valueType, &data, &dataSize) != ErrorSuccess)
            {
                return false;
            }

            return valueType == RegDword && data != 0;
        }
        catch
        {
            return false;
        }
        finally
        {
            if (key != nint.Zero)
            {
                RegCloseKey(key);
            }
        }
    }

    public static unsafe bool ReadHighContrastEnabled()
    {
        try
        {
            var hc = new HighContrastW
            {
                cbSize = (uint)sizeof(HighContrastW),
            };
            if (SystemParametersInfoW(SpiGetHighContrast, hc.cbSize, &hc, 0))
            {
                return (hc.dwFlags & HcfHighContrastOn) != 0;
            }
        }
        catch
        {
            // Default to standard contrast when unavailable.
        }

        return false;
    }

    /// <summary>
    /// Ensures the 5-state <c>HICON</c> cache matches the given DPI, taskbar polarity, and contrast
    /// setting, rebuilding only on change and returning the handle for <paramref name="status"/>.
    /// Any superseded handles are retained until <see cref="FlushRetiredIcons"/> (or <see cref="Dispose"/>)
    /// so <c>Shell_NotifyIconW</c> never observes a freed handle mid-swap.
    /// </summary>
    public nint GetIcon(
        TrayVoiceStatus status,
        uint dpi,
        bool isLightTaskbar,
        bool highContrast,
        out bool cacheRebuilt)
    {
        uint effectiveDpi = dpi > 0 ? dpi : DefaultDpi;
        var requestedKey = new CacheKey(effectiveDpi, isLightTaskbar, highContrast);
        int index = Math.Clamp((int)status, 0, StateCount - 1);

        lock (_sync)
        {
            if (_disposed)
            {
                cacheRebuilt = false;
                return nint.Zero;
            }

            if (_cachedIcons is not null && _cacheKey == requestedKey)
            {
                cacheRebuilt = false;
                return _cachedIcons[index];
            }

            int pixelSize = ResolveTrayIconSizePixels(effectiveDpi);
            nint[] nextIcons = BuildIconSet(pixelSize, isLightTaskbar, highContrast);

            if (_cachedIcons is not null)
            {
                foreach (nint oldHandle in _cachedIcons)
                {
                    if (oldHandle != nint.Zero)
                    {
                        _retiredHandles.Add(oldHandle);
                    }
                }
            }

            _cachedIcons = nextIcons;
            _cacheKey = requestedKey;
            cacheRebuilt = true;
            return nextIcons[index];
        }
    }

    /// <summary>
    /// Destroys all superseded <c>HICON</c> handles after <c>Shell_NotifyIconW</c> completes.
    /// </summary>
    public void FlushRetiredIcons()
    {
        nint[]? toDestroy = null;
        lock (_sync)
        {
            if (_retiredHandles.Count == 0)
            {
                return;
            }

            toDestroy = [.. _retiredHandles];
            _retiredHandles.Clear();
        }

        DestroyHandles(toDestroy);
    }

    public void Dispose()
    {
        nint[]? active;
        nint[]? retired;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            active = _cachedIcons;
            _cachedIcons = null;
            retired = _retiredHandles.Count > 0 ? [.. _retiredHandles] : null;
            _retiredHandles.Clear();
        }

        DestroyHandles(active);
        DestroyHandles(retired);
    }

    private static void DestroyHandles(nint[]? handles)
    {
        if (handles is null)
        {
            return;
        }

        foreach (nint handle in handles)
        {
            if (handle != nint.Zero)
            {
                DestroyIcon(handle);
            }
        }
    }

    private static nint[] BuildIconSet(int pixelSize, bool isLightTaskbar, bool highContrast)
    {
        var icons = new nint[StateCount];
        uint[] pixels = new uint[pixelSize * pixelSize];

        for (int i = 0; i < StateCount; i++)
        {
            var status = (TrayVoiceStatus)i;
            RenderStatusPixels(status, pixelSize, isLightTaskbar, highContrast, pixels);
            icons[i] = CreateIconFromPremultipliedBgra(pixelSize, pixels);
        }

        return icons;
    }

    private static unsafe nint CreateIconFromPremultipliedBgra(int size, ReadOnlySpan<uint> pixels)
    {
        nint hdc = nint.Zero;
        nint hbmColor = nint.Zero;
        nint hbmMask = nint.Zero;

        try
        {
            hdc = GetDC(nint.Zero);
            var header = new BitmapV5Header
            {
                bV5Size = (uint)sizeof(BitmapV5Header),
                bV5Width = size,
                bV5Height = -size, // Top-down DIB so row 0 is the top edge.
                bV5Planes = 1,
                bV5BitCount = 32,
                bV5Compression = BiBitfields,
                bV5SizeImage = (uint)(size * size * sizeof(uint)),
                bV5RedMask = 0x00FF0000,
                bV5GreenMask = 0x0000FF00,
                bV5BlueMask = 0x000000FF,
                bV5AlphaMask = 0xFF000000,
                bV5CSType = LcsSRgb,
            };

            void* bitsPtr = null;
            hbmColor = CreateDIBSection(hdc, &header, DibRgbColors, out bitsPtr, nint.Zero, 0);
            if (hbmColor == nint.Zero || bitsPtr is null)
            {
                return nint.Zero;
            }

            pixels.CopyTo(new Span<uint>(bitsPtr, size * size));

            // 32-bit alpha icons require a valid zeroed 1-bpp monochrome AND mask.
            int maskStride = ((size + 15) / 16) * 2;
            int maskByteCount = maskStride * size;
            byte[] maskBytes = new byte[maskByteCount];
            fixed (byte* maskPtr = maskBytes)
            {
                hbmMask = CreateBitmap(size, size, 1, 1, maskPtr);
            }

            if (hbmMask == nint.Zero)
            {
                return nint.Zero;
            }

            var iconInfo = new IconInfo
            {
                fIcon = 1,
                xHotspot = 0,
                yHotspot = 0,
                hbmMask = hbmMask,
                hbmColor = hbmColor,
            };
            return CreateIconIndirect(&iconInfo);
        }
        finally
        {
            if (hbmMask != nint.Zero)
            {
                DeleteObject(hbmMask);
            }

            if (hbmColor != nint.Zero)
            {
                DeleteObject(hbmColor);
            }

            if (hdc != nint.Zero)
            {
                ReleaseDC(nint.Zero, hdc);
            }
        }
    }

    private static void RenderStatusPixels(
        TrayVoiceStatus status,
        int pixelSize,
        bool isLightTaskbar,
        bool highContrast,
        Span<uint> dst)
    {
        float pxToUnit = CanvasUnits / pixelSize;
        float aaWidth = MathF.Max(0.45f, pxToUnit);

        TrayIconBadge badge = TrayStatusReducer.ResolveBadge(status);
        bool hasBadge = badge != TrayIconBadge.None;
        bool hasGlow = status == TrayVoiceStatus.Talking;

        // Top-down equivalents of Apple's (-1.0, +0.5) bottom-left offset and (15.6, 6.2) badge center.
        float personCenterX = hasBadge ? 10.0f : 11.0f;
        float personCenterY = hasBadge ? 10.5f : 11.0f;
        const float badgeCenterX = 15.6f;
        const float badgeCenterY = 15.8f;

        float knockoutPad = highContrast ? 1.6f : 1.2f;
        float outerGlowOpacity = highContrast ? 0.88f : 0.72f;
        float innerGlowOpacity = highContrast ? 0.88f : 0.50f;
        float stateAlpha = status == TrayVoiceStatus.Disconnected
            ? TrayStatusReducer.DisconnectedAlpha
            : 1.0f;

        (float cr, float cg, float cb) = ResolveInkColor(status, isLightTaskbar);

        for (int py = 0; py < pixelSize; py++)
        {
            float y = (py + 0.5f) * pxToUnit;
            int rowOffset = py * pixelSize;

            for (int px = 0; px < pixelSize; px++)
            {
                float x = (px + 0.5f) * pxToUnit;

                float dPerson = SdPersonSilhouette(x - personCenterX, y - personCenterY, highContrast);
                float personAlpha = SmoothCoverage(dPerson, aaWidth);

                float alpha = 0.0f;
                if (hasGlow)
                {
                    float dOutside = MathF.Max(0.0f, dPerson);
                    float edgeDist = MathF.Min(MathF.Min(x, CanvasUnits - x), MathF.Min(y, CanvasUnits - y));
                    float edgeFade = SmoothStep(0.35f, 2.0f, edgeDist);

                    // Soft two-layer Gaussian bloom matching Apple's 3.2pt / 1.4pt shadow radii without edge clipping.
                    float outerGlow = MathF.Exp(-(dOutside * dOutside) / (2.0f * 1.45f * 1.45f)) * outerGlowOpacity * edgeFade;
                    float innerGlow = MathF.Exp(-(dOutside * dOutside) / (2.0f * 0.62f * 0.62f)) * innerGlowOpacity * edgeFade;
                    float glowAlpha = 1.0f - (1.0f - outerGlow) * (1.0f - innerGlow);

                    alpha = 1.0f - (1.0f - glowAlpha) * (1.0f - personAlpha);
                }
                else
                {
                    alpha = personAlpha;
                }

                if (hasBadge)
                {
                    float bx = x - badgeCenterX;
                    float by = y - badgeCenterY;

                    float dBadgeShape = badge == TrayIconBadge.Muted
                        ? SdMutedBadge(bx, by, highContrast)
                        : SdDeafenedBadge(bx, by, highContrast);

                    float dSlash = SdSegment(bx, by, -2.55f, -2.55f, 2.55f, 2.55f) - (highContrast ? 0.58f : 0.48f);
                    float dSlashCut = SdSegment(bx, by, -2.55f, -2.55f, 2.55f, 2.55f) - (highContrast ? 0.98f : 0.85f);

                    float dBadgeCut = MathF.Min(dBadgeShape, dSlash);
                    float knockoutMask = SmoothStep(0.0f, aaWidth, dBadgeCut - knockoutPad);
                    alpha *= knockoutMask;

                    // Cut a crisp transparent gap next to the diagonal slash so it reads clearly at 16px.
                    float dGlyph = MathF.Max(dBadgeShape, -dSlashCut);
                    float dBadgeCombined = MathF.Min(dGlyph, dSlash);
                    float badgeAlpha = SmoothCoverage(dBadgeCombined, aaWidth);

                    alpha = 1.0f - (1.0f - alpha) * (1.0f - badgeAlpha);
                }

                alpha = Math.Clamp(alpha * stateAlpha, 0.0f, 1.0f);
                dst[rowOffset + px] = PackPremultipliedBgra(cr, cg, cb, alpha);
            }
        }
    }

    private static (float R, float G, float B) ResolveInkColor(TrayVoiceStatus status, bool isLightTaskbar) => status switch
    {
        TrayVoiceStatus.Talking => (0x34 / 255.0f, 0xC7 / 255.0f, 0x59 / 255.0f),
        TrayVoiceStatus.Muted => (0xFF / 255.0f, 0x95 / 255.0f, 0x00 / 255.0f),
        TrayVoiceStatus.Deafened => (0xFF / 255.0f, 0x3B / 255.0f, 0x30 / 255.0f),
        _ when isLightTaskbar => (0x1C / 255.0f, 0x1C / 255.0f, 0x1E / 255.0f),
        _ => (1.0f, 1.0f, 1.0f),
    };

    private static uint PackPremultipliedBgra(float r, float g, float b, float a)
    {
        uint ai = (uint)Math.Clamp((int)MathF.Round(a * 255.0f), 0, 255);
        uint ri = (uint)Math.Clamp((int)MathF.Round(r * a * 255.0f), 0, (int)ai);
        uint gi = (uint)Math.Clamp((int)MathF.Round(g * a * 255.0f), 0, (int)ai);
        uint bi = (uint)Math.Clamp((int)MathF.Round(b * a * 255.0f), 0, (int)ai);
        return (ai << 24) | (ri << 16) | (gi << 8) | bi;
    }

    private static float SdPersonSilhouette(float x, float y, bool highContrast)
    {
        float headRadius = highContrast ? 2.8f : 2.65f;
        float dHead = SdCircle(x, y + 3.55f, headRadius);

        float torsoHalfW = highContrast ? 5.35f : 5.1f;
        float torsoHalfH = highContrast ? 2.85f : 2.7f;
        float topRadius = highContrast ? 4.7f : 4.5f;
        float bottomRadius = 1.4f;
        float dTorso = SdRoundedBox(
            x,
            y - 3.35f,
            torsoHalfW,
            torsoHalfH,
            topLeft: topRadius,
            topRight: topRadius,
            bottomRight: bottomRadius,
            bottomLeft: bottomRadius);

        return MathF.Min(dHead, dTorso);
    }

    private static float SdMutedBadge(float x, float y, bool highContrast)
    {
        float stroke = highContrast ? 0.48f : 0.40f;
        // Microphone capsule body.
        float dCapsule = SdSegment(x, y, 0.0f, -1.85f, 0.0f, -0.25f) - (highContrast ? 1.15f : 1.05f);
        // U-cradle around lower half of mic capsule.
        float dCradle = MathF.Abs(SdArcU(x, y + 0.15f, 1.95f)) - stroke;
        // Vertical stem and base stand.
        float dStem = SdSegment(x, y, 0.0f, 1.80f, 0.0f, 2.75f) - stroke;
        float dBase = SdSegment(x, y, -1.15f, 2.75f, 1.15f, 2.75f) - stroke;
        return MathF.Min(MathF.Min(dCapsule, dCradle), MathF.Min(dStem, dBase));
    }

    private static float SdDeafenedBadge(float x, float y, bool highContrast)
    {
        // Compact speaker box on the left side.
        float dBox = SdRoundedBox(x + 1.55f, y, 0.95f, 1.25f, 0.25f, 0.25f, 0.25f, 0.25f);
        // Flared speaker cone sloping right.
        float dCone = SdTriangle(
            x,
            y,
            ax: -1.55f, ay: 0.0f,
            bx: 1.00f, by: -2.55f,
            cx: 1.00f, cy: 2.55f);
        float dSpeaker = MathF.Min(dBox, dCone);

        // Short sound-wave arc on the right edge (broken cleanly by the diagonal slash).
        float dWave = float.MaxValue;
        float angle = MathF.Atan2(y, x - 0.85f);
        if (MathF.Abs(angle) <= 0.72f)
        {
            float dist = MathF.Sqrt((x - 0.85f) * (x - 0.85f) + y * y);
            dWave = MathF.Abs(dist - 1.55f) - (highContrast ? 0.44f : 0.36f);
        }

        return MathF.Min(dSpeaker, dWave);
    }

    private static float SdCircle(float x, float y, float r) => MathF.Sqrt(x * x + y * y) - r;

    private static float SdArcU(float x, float y, float r)
    {
        if (y >= 0.0f)
        {
            return MathF.Sqrt(x * x + y * y) - r;
        }

        float dx = MathF.Abs(x) - r;
        return MathF.Sqrt(dx * dx + y * y);
    }

    private static float SdSegment(float px, float py, float ax, float ay, float bx, float by)
    {
        float pax = px - ax;
        float pay = py - ay;
        float bax = bx - ax;
        float bay = by - ay;
        float denom = bax * bax + bay * bay;
        float h = denom > 0.0f ? Math.Clamp((pax * bax + pay * bay) / denom, 0.0f, 1.0f) : 0.0f;
        float dx = pax - bax * h;
        float dy = pay - bay * h;
        return MathF.Sqrt(dx * dx + dy * dy);
    }

    private static float SdRoundedBox(
        float x,
        float y,
        float halfW,
        float halfH,
        float topLeft,
        float topRight,
        float bottomRight,
        float bottomLeft)
    {
        float r = x >= 0.0f
            ? (y >= 0.0f ? bottomRight : topRight)
            : (y >= 0.0f ? bottomLeft : topLeft);
        r = MathF.Min(r, MathF.Min(halfW, halfH));
        float qx = MathF.Abs(x) - halfW + r;
        float qy = MathF.Abs(y) - halfH + r;
        float outsideX = MathF.Max(qx, 0.0f);
        float outsideY = MathF.Max(qy, 0.0f);
        return MathF.Min(MathF.Max(qx, qy), 0.0f)
            + MathF.Sqrt(outsideX * outsideX + outsideY * outsideY)
            - r;
    }

    private static float SdTriangle(
        float px,
        float py,
        float ax,
        float ay,
        float bx,
        float by,
        float cx,
        float cy)
    {
        float e0x = bx - ax, e0y = by - ay;
        float e1x = cx - bx, e1y = cy - by;
        float e2x = ax - cx, e2y = ay - cy;

        float v0x = px - ax, v0y = py - ay;
        float v1x = px - bx, v1y = py - by;
        float v2x = px - cx, v2y = py - cy;

        float t0 = Math.Clamp((v0x * e0x + v0y * e0y) / (e0x * e0x + e0y * e0y), 0.0f, 1.0f);
        float t1 = Math.Clamp((v1x * e1x + v1y * e1y) / (e1x * e1x + e1y * e1y), 0.0f, 1.0f);
        float t2 = Math.Clamp((v2x * e2x + v2y * e2y) / (e2x * e2x + e2y * e2y), 0.0f, 1.0f);

        float pq0x = v0x - e0x * t0, pq0y = v0y - e0y * t0;
        float pq1x = v1x - e1x * t1, pq1y = v1y - e1y * t1;
        float pq2x = v2x - e2x * t2, pq2y = v2y - e2y * t2;

        float s = MathF.Sign(e0x * e2y - e0y * e2x);
        float d0 = pq0x * pq0x + pq0y * pq0y;
        float d1 = pq1x * pq1x + pq1y * pq1y;
        float d2 = pq2x * pq2x + pq2y * pq2y;

        float c0 = s * (v0x * e0y - v0y * e0x);
        float c1 = s * (v1x * e1y - v1y * e1x);
        float c2 = s * (v2x * e2y - v2y * e2x);

        float minDistSq = MathF.Min(d0, MathF.Min(d1, d2));
        float minCross = MathF.Min(c0, MathF.Min(c1, c2));
        return -MathF.Sqrt(minDistSq) * MathF.Sign(minCross);
    }

    private static float SmoothCoverage(float signedDistance, float aaWidth) =>
        1.0f - SmoothStep(-0.5f * aaWidth, 0.5f * aaWidth, signedDistance);

    private static float SmoothStep(float edge0, float edge1, float x)
    {
        if (edge1 <= edge0)
        {
            return x >= edge1 ? 1.0f : 0.0f;
        }

        float t = Math.Clamp((x - edge0) / (edge1 - edge0), 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    }
}
