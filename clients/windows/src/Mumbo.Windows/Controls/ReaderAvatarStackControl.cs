using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows.Controls;

/// <summary>
/// Ref-counted <see cref="CancellationTokenSource"/> scope that defers <see cref="CancellationTokenSource.Dispose"/>
/// until both its owner cancels/releases it AND all async avatar loads using its token finish,
/// preventing <see cref="ObjectDisposedException"/> under rapid SSE updates.
/// </summary>
public sealed class AvatarLoadScope
{
    private readonly CancellationTokenSource _cts = new();
    private int _refCount = 1; // Owner holds initial ref.

    public CancellationToken Token => _cts.Token;

    public bool TryAcquire()
    {
        while (true)
        {
            int current = Volatile.Read(ref _refCount);
            if (current <= 0)
            {
                return false;
            }

            if (Interlocked.CompareExchange(ref _refCount, current + 1, current) == current)
            {
                return true;
            }
        }
    }

    public void Release()
    {
        if (Interlocked.Decrement(ref _refCount) == 0)
        {
            _cts.Dispose();
        }
    }

    public void CancelAndReleaseOwner()
    {
        try
        {
            _cts.Cancel();
        }
        catch (ObjectDisposedException)
        {
        }

        Release();
    }
}

/// <summary>
/// Shared native WinUI 3 helpers rendering Apple-benchmark (<c>docs/ui-reference/read-receipts-who-read/</c>)
/// circular reader avatars, overlapping mini-avatar stacks (<c>16px</c>, <c>-4px</c> overlap, <c>1.5px</c> ring,
/// max <c>5</c> + <c>+N</c> capsule), and transparent interactive button state overrides.
/// </summary>
public static class ReaderAvatarStackHelper
{
    private static readonly SolidColorBrush WhiteBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush TransparentBrush =
        new(global::Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00));
    private static readonly FontFamily MonoFontFamily = new("Cascadia Mono, Consolas");

    /// <summary>
    /// Builds a circular reader avatar at 100% opacity using the 6-color WCAG AA deterministic
    /// fallback palette and optional async avatar bytes loader (skipped when <paramref name="hasAvatar"/> is false).
    /// </summary>
    public static Grid BuildSingleAvatar(
        string userId,
        string displayName,
        double size,
        bool? hasAvatar,
        string? avatarETag,
        global::Windows.UI.Color? ringColor,
        double ringThickness,
        Func<string, string?, CancellationToken, Task<byte[]?>>? loadAvatarBytesAsync,
        AvatarLoadScope? loadScope)
    {
        (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(
            string.IsNullOrWhiteSpace(userId) ? displayName : userId);
        var fallbackBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, r, g, b));
        string initial = AvatarFallbackStyle.GetInitialCharacter(displayName, userId);

        var host = new Grid
        {
            Width = size,
            Height = size,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center,
        };

        var innerSize = ringColor.HasValue ? Math.Max(1.0, size - ringThickness) : size;
        var fallbackCircle = new Ellipse
        {
            Width = innerSize,
            Height = innerSize,
            Fill = fallbackBrush,
            Opacity = 1.0,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        host.Children.Add(fallbackCircle);

        double fontSize = Math.Max(8.0, Math.Round(size * 0.50));
        var initialText = new TextBlock
        {
            Text = initial,
            FontSize = fontSize,
            FontWeight = FontWeights.Bold,
            Foreground = WhiteBrush,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            TextAlignment = TextAlignment.Center,
            IsHitTestVisible = false,
        };
        host.Children.Add(initialText);

        if (hasAvatar != false
            && loadAvatarBytesAsync is not null
            && !string.IsNullOrWhiteSpace(userId)
            && loadScope is not null
            && loadScope.TryAcquire())
        {
            var imageBrush = new ImageBrush { Stretch = Stretch.UniformToFill };
            var imageEllipse = new Ellipse
            {
                Width = innerSize,
                Height = innerSize,
                Fill = imageBrush,
                Opacity = 0.0,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                IsHitTestVisible = false,
            };
            host.Children.Add(imageEllipse);

            _ = LoadAndApplyAvatarAsync(
                userId,
                avatarETag,
                size,
                imageBrush,
                imageEllipse,
                initialText,
                loadAvatarBytesAsync,
                loadScope);
        }

        if (ringColor is global::Windows.UI.Color color && ringThickness > 0.0)
        {
            host.Children.Add(new Ellipse
            {
                Width = size,
                Height = size,
                Stroke = new SolidColorBrush(color),
                StrokeThickness = ringThickness,
                Fill = TransparentBrush,
                IsHitTestVisible = false,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            });
        }

        AutomationProperties.SetAccessibilityView(host, AccessibilityView.Raw);
        return host;
    }

    private static async Task LoadAndApplyAvatarAsync(
        string userId,
        string? avatarETag,
        double logicalSize,
        ImageBrush targetBrush,
        Ellipse imageEllipse,
        TextBlock initialText,
        Func<string, string?, CancellationToken, Task<byte[]?>> loader,
        AvatarLoadScope loadScope)
    {
        try
        {
            CancellationToken cancellationToken = loadScope.Token;
            if (cancellationToken.IsCancellationRequested)
            {
                return;
            }

            int decodePx = Math.Clamp((int)Math.Ceiling(logicalSize * 2.0), 32, 128);
            string? etagKey = !string.IsNullOrWhiteSpace(avatarETag)
                ? DecodedImageBudget.BuildAvatarKey(userId, avatarETag, decodePx, 0)
                : null;
            if (etagKey is not null && DecodedImageCache.Avatars.TryGet(etagKey, out BitmapImage? cachedByEtag))
            {
                targetBrush.ImageSource = cachedByEtag;
                imageEllipse.Opacity = 1.0;
                initialText.Opacity = 0.0;
                return;
            }

            long cacheGen = DecodedImageCache.Avatars.CurrentGeneration;
            byte[]? bytes = await loader(userId, avatarETag, cancellationToken);
            if (cancellationToken.IsCancellationRequested || bytes is not { Length: > 0 })
            {
                return;
            }

            string cacheKey = etagKey ?? DecodedImageBudget.BuildContentKey($"av:{userId}", bytes, decodePx, 0);
            if (DecodedImageCache.Avatars.TryGet(cacheKey, out BitmapImage? cachedByContent))
            {
                targetBrush.ImageSource = cachedByContent;
                imageEllipse.Opacity = 1.0;
                initialText.Opacity = 0.0;
                return;
            }

            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(
                bytes,
                decodePixelWidth: decodePx,
                decodePixelHeight: decodePx,
                cancellationToken: cancellationToken);
            if (cancellationToken.IsCancellationRequested)
            {
                return;
            }

            int width = bitmap.PixelWidth > 0 ? bitmap.PixelWidth : decodePx;
            int height = bitmap.PixelHeight > 0 ? bitmap.PixelHeight : decodePx;
            DecodedImageCache.Avatars.Set(
                cacheKey,
                bitmap,
                DecodedImageBudget.EstimateDecodedBytes(width, height),
                cacheGen);

            targetBrush.ImageSource = bitmap;
            imageEllipse.Opacity = 1.0;
            initialText.Opacity = 0.0;
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception)
        {
            // Keep deterministic WCAG AA initial fallback on decode or network error.
        }
        finally
        {
            loadScope.Release();
        }
    }

    /// <summary>
    /// Creates a horizontal watermark mini-avatar stack (<c>16px</c> circular avatars,
    /// <c>-4px</c> overlap, <c>1.5px</c> canvas ring, max <c>5</c> + <c>+N</c> capsule).
    /// </summary>
    public static StackPanel BuildMiniAvatarStack(
        IReadOnlyList<MessageReader> readers,
        global::Windows.UI.Color ringColor,
        bool isLightTheme,
        Func<string, string?, CancellationToken, Task<byte[]?>>? loadAvatarBytesAsync,
        AvatarLoadScope? loadScope)
    {
        ReaderAvatarStackSlice slice = ReaderAvatarStackMetrics.Slice(readers, ReadReceiptUiTokens.MaxVisibleMiniAvatars);
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 0,
            VerticalAlignment = VerticalAlignment.Center,
        };

        int count = slice.Visible.Count;
        for (int i = 0; i < count; i++)
        {
            MessageReader reader = slice.Visible[i];
            Grid avatar = BuildSingleAvatar(
                userId: reader.Identity,
                displayName: reader.DisplayName,
                size: ReadReceiptUiTokens.MiniAvatarSize,
                hasAvatar: reader.HasAvatar,
                avatarETag: reader.AvatarETag,
                ringColor: ringColor,
                ringThickness: ReadReceiptUiTokens.MiniAvatarRingWidth,
                loadAvatarBytesAsync: loadAvatarBytesAsync,
                loadScope: loadScope);
            if (i > 0)
            {
                avatar.Margin = new Thickness(ReadReceiptUiTokens.MiniAvatarOverlap, 0, 0, 0);
            }

            Canvas.SetZIndex(avatar, count - i);
            panel.Children.Add(avatar);
        }

        if (slice.OverflowCount > 0)
        {
            var capsuleBg = isLightTheme
                ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x1F, 0x00, 0x00, 0x00))
                : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x1F, 0xFF, 0xFF, 0xFF));
            var capsuleFg = isLightTheme
                ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x1C, 0x1C, 0x1E))
                : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xF5, 0xF5, 0xF7));
            var capsule = new Border
            {
                MinWidth = ReadReceiptUiTokens.OverflowCapsuleMinWidth,
                Height = ReadReceiptUiTokens.OverflowCapsuleHeight,
                CornerRadius = new CornerRadius(ReadReceiptUiTokens.OverflowCapsuleHeight * 0.5),
                Padding = new Thickness(ReadReceiptUiTokens.OverflowCapsuleHorizontalPadding, 0, ReadReceiptUiTokens.OverflowCapsuleHorizontalPadding, 0),
                Background = capsuleBg,
                BorderBrush = new SolidColorBrush(ringColor),
                BorderThickness = new Thickness(ReadReceiptUiTokens.MiniAvatarRingWidth),
                Margin = new Thickness(count > 0 ? ReadReceiptUiTokens.MiniAvatarOverlap : 0, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = $"+{slice.OverflowCount}",
                    FontSize = ReadReceiptUiTokens.OverflowCapsuleFontSize,
                    FontWeight = FontWeights.SemiBold,
                    FontFamily = MonoFontFamily,
                    Foreground = capsuleFg,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                    TextAlignment = TextAlignment.Center,
                },
            };
            Canvas.SetZIndex(capsule, 0);
            AutomationProperties.SetAccessibilityView(capsule, AccessibilityView.Raw);
            panel.Children.Add(capsule);
        }

        AutomationProperties.SetName(panel, ReadReceiptPolicy.FormatReaderSummary(readers));
        return panel;
    }

    /// <summary>
    /// Applies matching hover, pressed, and foreground resource overrides for transparent
    /// inline receipt buttons so WinUI 3 never flashes default gray/invisible states.
    /// </summary>
    public static void ApplyTransparentButtonResources(Button button, bool isLightTheme)
    {
        var hoverBg = isLightTheme
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x10, 0x00, 0x00, 0x00))
            : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF));
        var pressedBg = isLightTheme
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x1A, 0x00, 0x00, 0x00))
            : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x24, 0xFF, 0xFF, 0xFF));
        var fg = isLightTheme
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xB8, 0x3C, 0x3C, 0x43))
            : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xB3, 0xEB, 0xEB, 0xF5));

        button.Background = TransparentBrush;
        button.BorderBrush = TransparentBrush;
        button.BorderThickness = new Thickness(0);
        button.Foreground = fg;
        button.Resources["ButtonBackground"] = TransparentBrush;
        button.Resources["ButtonBackgroundPointerOver"] = hoverBg;
        button.Resources["ButtonBackgroundPressed"] = pressedBg;
        button.Resources["ButtonBorderBrush"] = TransparentBrush;
        button.Resources["ButtonBorderBrushPointerOver"] = TransparentBrush;
        button.Resources["ButtonBorderBrushPressed"] = TransparentBrush;
        button.Resources["ButtonForeground"] = fg;
        button.Resources["ButtonForegroundPointerOver"] = fg;
        button.Resources["ButtonForegroundPressed"] = fg;
    }
}
