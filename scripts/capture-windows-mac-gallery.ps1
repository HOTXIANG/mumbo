# Starts the macOS controls sample in each state and photographs the window as Windows composes it.
param(
    [Parameter(Mandatory)] [string] $Exe,
    [Parameter(Mandatory)] [string] $Out
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int t, uint flags);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out Rect r, int size);
}
'@
[void][Win]::SetProcessDPIAware()
New-Item -ItemType Directory -Force $Out | Out-Null
$Out = (Resolve-Path $Out).Path
$Exe = (Resolve-Path $Exe).Path

# A larger desktop leaves room for the window at 2x. Unsupported sizes only print a message, so check each one.
foreach ($size in @(@(2560, 1600), @(2560, 1440), @(1920, 1440), @(1920, 1200), @(1920, 1080), @(1600, 1200))) {
    try { Set-DisplayResolution -Width $size[0] -Height $size[1] -Force | Out-Null } catch { Write-Host "No $($size -join 'x'): $_" }
    Start-Sleep 1
    if ((Get-CimInstance Win32_VideoController | Select-Object -First 1).CurrentHorizontalResolution -eq $size[0]) { break }
}
Start-Sleep 2
$screen = Get-CimInstance Win32_VideoController | Select-Object -First 1 CurrentHorizontalResolution, CurrentVerticalResolution
Write-Host "Desktop: $screen"
$scale = if ($screen.CurrentHorizontalResolution -ge 1840 -and $screen.CurrentVerticalResolution -ge 1400) { '2' }
         elseif ($screen.CurrentVerticalResolution -ge 1060) { '1.4' } else { '1' }

$states = @(
    @{ Name = 'servers-light'; Page = 'servers'; Theme = 'light'; Draft = '' },
    @{ Name = 'servers-dark'; Page = 'servers'; Theme = 'dark'; Draft = '' },
    @{ Name = 'light'; Page = 'chat'; Theme = 'light'; Draft = '' },
    @{ Name = 'dark'; Page = 'chat'; Theme = 'dark'; Draft = '' },
    @{ Name = 'light-typing'; Page = 'chat'; Theme = 'light'; Draft = "正在输入的内容会让输入框长高，`r发送按钮出现在右下角。" },
    @{ Name = 'dark-typing'; Page = 'chat'; Theme = 'dark'; Draft = "正在输入的内容会让输入框长高，`r发送按钮出现在右下角。" }
)
foreach ($state in $states) {
    $env:MUMBO_GALLERY_PAGE = $state.Page
    $env:MUMBO_GALLERY_THEME = $state.Theme
    $env:MUMBO_GALLERY_DRAFT = $state.Draft
    $env:MUMBO_GALLERY_SCALE = $scale
    $app = Start-Process $Exe -PassThru
    try {
        for ($i = 0; $i -lt 40 -and !$app.HasExited -and $app.MainWindowHandle -eq 0; $i++) { Start-Sleep -Milliseconds 500; $app.Refresh() }
        if ($app.HasExited -or $app.MainWindowHandle -eq 0) {
            Get-Content "$env:LOCALAPPDATA/Mumbo/logs/crash.log" -Tail 40 -ErrorAction SilentlyContinue
            throw "The gallery did not open a window ($($state.Name))"
        }
        [void][Win]::SetWindowPos($app.MainWindowHandle, [IntPtr]::Zero, 0, 0, 0, 0, 0x41)
        [void][Win]::SetForegroundWindow($app.MainWindowHandle)
        Start-Sleep 4
        $app.Refresh()
        if ($app.HasExited) {
            Get-Content "$env:LOCALAPPDATA/Mumbo/logs/crash.log" -Tail 40 -ErrorAction SilentlyContinue
            throw "The gallery closed early ($($state.Name))"
        }
        $r = New-Object Win+Rect
        [void][Win]::DwmGetWindowAttribute($app.MainWindowHandle, 9, [ref]$r, 16)
        $bitmap = New-Object System.Drawing.Bitmap ($r.Right - $r.Left), ($r.Bottom - $r.Top)
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $graphics.CopyFromScreen($r.Left, $r.Top, 0, 0, $bitmap.Size)
        $bitmap.Save((Join-Path $Out "$($state.Name).png"))
        Write-Host "$($state.Name): $($bitmap.Width)x$($bitmap.Height) at scale $scale"
        $graphics.Dispose(); $bitmap.Dispose()
    } finally {
        if (!$app.HasExited) { $app.Kill(); $app.WaitForExit() }
    }
}
