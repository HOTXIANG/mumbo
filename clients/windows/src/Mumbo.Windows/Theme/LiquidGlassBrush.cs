using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Effects;
using Microsoft.UI.Composition;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using FoundationPoint = global::Windows.Foundation.Point;
using PowerManager = global::Windows.System.Power.PowerManager;
using EnergySaverStatus = global::Windows.System.Power.EnergySaverStatus;
using UiColor = global::Windows.UI.Color;
using UISettings = global::Windows.UI.ViewManagement.UISettings;
using AccessibilitySettings = global::Windows.UI.ViewManagement.AccessibilitySettings;

namespace Mumbo.Windows.Theme;

/// <summary>
/// WinUI 3 <see cref="XamlCompositionBrushBase"/> implementing Mumbo's native Liquid Glass material
/// using Composition-compatible Win2D effects (<see cref="GaussianBlurEffect"/>, <see cref="SaturationEffect"/>,
/// <see cref="ColorSourceEffect"/>, and <see cref="CompositeEffect"/>) backed by <see cref="CompositionBackdropBrush"/>.
/// <para>
/// Automatically degrades to lightweight frosted blur or solid translucent tint when
/// <see cref="UISettings.AdvancedEffectsEnabled"/> is false, <see cref="UISettings.AnimationsEnabled"/> is false,
/// software/WARP rendering is active, energy saver is on, high contrast is enabled, or when
/// <see cref="SurfaceRole"/> is <see cref="LiquidGlassSurfaceRole.ScrollingRow"/>.
/// </para>
/// <para>
/// Note: Win2D's displacement-map effect is marked <c>[NoComposition]</c> and rejected by
/// <c>Compositor.CreateEffectFactory</c>; this brush uses the officially supported Composition effect pipeline
/// plus gradient specular edge highlights via <see cref="CreateSpecularBorderBrush"/>.
/// </para>
/// </summary>
public sealed class LiquidGlassBrush : XamlCompositionBrushBase
{
    private const string BackdropSourceName = "backdrop";

    private readonly DispatcherQueue? _dispatcherQueue;
    private UISettings? _uiSettings;
    private CompositionBackdropBrush? _backdropBrush;
    private CompositionEffectFactory? _effectFactory;
    private CompositionEffectBrush? _effectBrush;
    private CompositionColorBrush? _solidBrush;
    private bool _isConnected;
    private LiquidGlassSurfaceRole _surfaceRole;
    private bool _isLightTheme;
    private bool _isWindowActive = true;
    private bool? _animationsEnabledOverride;
    private bool? _isSoftwareRenderingOverride;
    private LiquidGlassMaterialTier _activeTier = LiquidGlassMaterialTier.SolidTranslucent;
    private LiquidGlassMaterialTokens _activeTokens;

    public LiquidGlassBrush()
        : this(LiquidGlassSurfaceRole.StaticChrome, isLightTheme: false, animationsEnabledOverride: null, isWindowActive: true)
    {
    }

    public LiquidGlassBrush(
        LiquidGlassSurfaceRole surfaceRole,
        bool isLightTheme = false,
        bool? animationsEnabledOverride = null,
        bool isWindowActive = true)
    {
        _surfaceRole = surfaceRole;
        _isLightTheme = isLightTheme;
        _isWindowActive = isWindowActive;
        _animationsEnabledOverride = animationsEnabledOverride;
        _dispatcherQueue = DispatcherQueue.GetForCurrentThread();
        _activeTokens = LiquidGlassMaterialPolicy.GetTokens(
            surfaceRole,
            LiquidGlassMaterialTier.SolidTranslucent,
            isLightTheme,
            isWindowActive);
        FallbackColor = ToUiColor(_activeTokens.FallbackColor);
    }

    /// <summary>Raised whenever the resolved <see cref="LiquidGlassMaterialTier"/> changes.</summary>
    public event EventHandler<LiquidGlassMaterialTier>? TierChanged;

    /// <summary>Gets or sets the surface classification controlling shader eligibility.</summary>
    public LiquidGlassSurfaceRole SurfaceRole
    {
        get => _surfaceRole;
        set
        {
            if (_surfaceRole == value)
            {
                return;
            }

            _surfaceRole = value;
            RebuildIfConnected();
        }
    }

    /// <summary>Gets or sets whether Light theme tokens are active.</summary>
    public bool IsLightTheme
    {
        get => _isLightTheme;
        set
        {
            if (_isLightTheme == value)
            {
                return;
            }

            _isLightTheme = value;
            RebuildIfConnected();
        }
    }

    /// <summary>Gets or sets whether the host window is currently focused/active (<c>CodeActivated</c> / <c>PointerActivated</c>).</summary>
    public bool IsWindowActive
    {
        get => _isWindowActive;
        set
        {
            if (_isWindowActive == value)
            {
                return;
            }

            _isWindowActive = value;
            RebuildIfConnected();
        }
    }

    /// <summary>Gets the most recently resolved material tier.</summary>
    public LiquidGlassMaterialTier ActiveTier => _activeTier;

    /// <summary>Gets the tokens backing the active material tier and theme.</summary>
    public LiquidGlassMaterialTokens ActiveTokens => _activeTokens;

    /// <summary>Gets or sets an optional override for software-rendering detection.</summary>
    public bool? IsSoftwareRenderingOverride
    {
        get => _isSoftwareRenderingOverride;
        set
        {
            if (_isSoftwareRenderingOverride == value)
            {
                return;
            }

            _isSoftwareRenderingOverride = value;
            RebuildIfConnected();
        }
    }

    /// <summary>Updates the OS animation preference override (or pass <see langword="null"/> to read live OS state).</summary>
    public void SetAnimationsEnabled(bool? animationsEnabled)
    {
        if (_animationsEnabledOverride == animationsEnabled)
        {
            return;
        }

        _animationsEnabledOverride = animationsEnabled;
        RebuildIfConnected();
    }

    /// <summary>Updates theme state and refreshes fallback/effect tokens cleanly.</summary>
    public void SetTheme(ElementTheme theme)
    {
        IsLightTheme = theme == ElementTheme.Light;
    }

    /// <summary>Updates active vs. inactive window state and refreshes glass tint/specular/saturation cleanly.</summary>
    public void SetWindowActive(bool isWindowActive)
    {
        IsWindowActive = isWindowActive;
    }

    /// <summary>Re-evaluates OS capabilities and rebuilds the underlying Composition brush if connected.</summary>
    public void Refresh()
    {
        RebuildIfConnected();
    }

    /// <summary>Creates a configured <see cref="LiquidGlassBrush"/> for a static chrome or overlay surface.</summary>
    public static LiquidGlassBrush CreateForChrome(
        LiquidGlassSurfaceRole role,
        ElementTheme theme,
        bool? animationsEnabled = null,
        bool isWindowActive = true) =>
        new(role, theme == ElementTheme.Light, animationsEnabled, isWindowActive);

    /// <summary>Creates a crisp vertical specular highlight border brush matching Apple's 0.75–1.0px glass rim.</summary>
    public static LinearGradientBrush CreateSpecularBorderBrush(
        LiquidGlassSurfaceRole role,
        ElementTheme theme,
        LiquidGlassMaterialTier? tierOverride = null,
        bool isWindowActive = true)
    {
        bool isLight = theme == ElementTheme.Light;
        LiquidGlassMaterialTier tier = tierOverride
            ?? LiquidGlassMaterialPolicy.ResolveTier(role, ReadEnvironment(animationsEnabledOverride: null, isWindowActive: isWindowActive));
        LiquidGlassMaterialTokens tokens = LiquidGlassMaterialPolicy.GetTokens(role, tier, isLight, isWindowActive);
        return CreateSpecularBorderBrush(tokens);
    }

    /// <summary>Creates a crisp vertical specular highlight border brush from resolved tokens.</summary>
    public static LinearGradientBrush CreateSpecularBorderBrush(LiquidGlassMaterialTokens tokens)
    {
        ArgumentNullException.ThrowIfNull(tokens);

        var brush = new LinearGradientBrush
        {
            StartPoint = new FoundationPoint(0.5, 0.0),
            EndPoint = new FoundationPoint(0.5, 1.0),
        };
        brush.GradientStops.Add(new GradientStop
        {
            Color = ToUiColor(tokens.SpecularTopColor),
            Offset = 0.0,
        });
        brush.GradientStops.Add(new GradientStop
        {
            Color = ToUiColor(tokens.BorderColor),
            Offset = 0.42,
        });
        brush.GradientStops.Add(new GradientStop
        {
            Color = ToUiColor(tokens.SpecularBottomColor),
            Offset = 1.0,
        });
        return brush;
    }

    /// <summary>Reads live OS transparency, animation, software-rendering, energy-saver, high-contrast, and window focus state safely.</summary>
    public static LiquidGlassEnvironment ReadEnvironment(
        bool? animationsEnabledOverride = null,
        bool? isSoftwareRenderingOverride = null,
        UISettings? uiSettings = null,
        bool isWindowActive = true)
    {
        bool transparencyEnabled = true;
        bool animationsEnabled = animationsEnabledOverride ?? true;
        bool isSoftwareRendering = isSoftwareRenderingOverride ?? false;
        bool isEnergySaverActive = false;
        bool isHighContrast = false;

        try
        {
            UISettings settings = uiSettings ?? new UISettings();
            transparencyEnabled = settings.AdvancedEffectsEnabled;
            if (!animationsEnabledOverride.HasValue)
            {
                animationsEnabled = settings.AnimationsEnabled;
            }
        }
        catch
        {
            // Keep safe defaults if UISettings is unavailable in a sandboxed/headless host.
        }

        if (!isSoftwareRenderingOverride.HasValue)
        {
            try
            {
                CanvasDevice device = CanvasDevice.GetSharedDevice();
                isSoftwareRendering = device.ForceSoftwareRenderer;
            }
            catch
            {
                isSoftwareRendering = true;
            }
        }

        try
        {
            isEnergySaverActive = PowerManager.EnergySaverStatus == EnergySaverStatus.On;
        }
        catch
        {
            isEnergySaverActive = false;
        }

        try
        {
            isHighContrast = new AccessibilitySettings().HighContrast;
        }
        catch
        {
            isHighContrast = false;
        }

        return new LiquidGlassEnvironment(
            TransparencyEnabled: transparencyEnabled,
            AnimationsEnabled: animationsEnabled,
            IsSoftwareRendering: isSoftwareRendering,
            IsEnergySaverActive: isEnergySaverActive,
            IsHighContrast: isHighContrast,
            IsWindowActive: isWindowActive);
    }

    /// <summary>Converts a <see cref="LiquidGlassColor"/> to a WinUI <see cref="UiColor"/>.</summary>
    public static UiColor ToUiColor(LiquidGlassColor color) =>
        UiColor.FromArgb(color.A, color.R, color.G, color.B);

    /// <inheritdoc />
    protected override void OnConnected()
    {
        base.OnConnected();
        _isConnected = true;
        SubscribeUiSettings();
        RebuildCompositionBrush();
    }

    /// <inheritdoc />
    protected override void OnDisconnected()
    {
        _isConnected = false;
        UnsubscribeUiSettings();
        DisposeCompositionResources();
        base.OnDisconnected();
    }

    private void RebuildIfConnected()
    {
        LiquidGlassEnvironment env = ReadEnvironment(_animationsEnabledOverride, _isSoftwareRenderingOverride, _uiSettings, _isWindowActive);
        LiquidGlassMaterialTier tier = LiquidGlassMaterialPolicy.ResolveTier(_surfaceRole, env);
        LiquidGlassMaterialTokens tokens = LiquidGlassMaterialPolicy.GetTokens(_surfaceRole, tier, _isLightTheme, _isWindowActive);
        FallbackColor = ToUiColor(tokens.FallbackColor);

        if (_isConnected)
        {
            RebuildCompositionBrush(tier, tokens);
        }
        else
        {
            UpdateActiveState(tier, tokens);
        }
    }

    private void RebuildCompositionBrush()
    {
        LiquidGlassEnvironment env = ReadEnvironment(_animationsEnabledOverride, _isSoftwareRenderingOverride, _uiSettings, _isWindowActive);
        LiquidGlassMaterialTier tier = LiquidGlassMaterialPolicy.ResolveTier(_surfaceRole, env);
        LiquidGlassMaterialTokens tokens = LiquidGlassMaterialPolicy.GetTokens(_surfaceRole, tier, _isLightTheme, _isWindowActive);
        RebuildCompositionBrush(tier, tokens);
    }

    private void RebuildCompositionBrush(LiquidGlassMaterialTier tier, LiquidGlassMaterialTokens tokens)
    {
        FallbackColor = ToUiColor(tokens.FallbackColor);
        DisposeCompositionResources();

        Compositor? compositor = null;
        try
        {
            compositor = CompositionTarget.GetCompositorForCurrentThread();
        }
        catch
        {
            // No compositor on current thread; XamlCompositionBrushBase will display FallbackColor.
        }

        if (compositor is null)
        {
            UpdateActiveState(LiquidGlassMaterialTier.SolidTranslucent, tokens);
            return;
        }

        if (tier is LiquidGlassMaterialTier.RefractiveGlass or LiquidGlassMaterialTier.FrostedAcrylic)
        {
            if (TryBuildBackdropEffectBrush(compositor, tier, tokens, out CompositionEffectBrush? effectBrush))
            {
                CompositionBrush = effectBrush;
                UpdateActiveState(tier, tokens);
                return;
            }
        }

        // Solid translucent fallback: zero backdrop sampling, guaranteed visible, never throws.
        LiquidGlassMaterialTokens solidTokens = LiquidGlassMaterialPolicy.GetTokens(
            _surfaceRole,
            LiquidGlassMaterialTier.SolidTranslucent,
            _isLightTheme,
            _isWindowActive);
        FallbackColor = ToUiColor(solidTokens.FallbackColor);
        try
        {
            _solidBrush = compositor.CreateColorBrush(ToUiColor(solidTokens.FallbackColor));
            CompositionBrush = _solidBrush;
        }
        catch
        {
            CompositionBrush = null;
        }

        UpdateActiveState(LiquidGlassMaterialTier.SolidTranslucent, solidTokens);
    }

    private bool TryBuildBackdropEffectBrush(
        Compositor compositor,
        LiquidGlassMaterialTier tier,
        LiquidGlassMaterialTokens tokens,
        out CompositionEffectBrush? createdBrush)
    {
        createdBrush = null;
        try
        {
            var backdropSource = new CompositionEffectSourceParameter(BackdropSourceName);
            var blurEffect = new GaussianBlurEffect
            {
                Name = "GlassBlur",
                BlurAmount = tokens.BlurRadius,
                BorderMode = EffectBorderMode.Hard,
                Optimization = EffectOptimization.Balanced,
                Source = backdropSource,
            };

            var tintEffect = new ColorSourceEffect
            {
                Name = "GlassTint",
                Color = ToUiColor(tokens.TintColor),
            };

            var compositeEffect = new CompositeEffect
            {
                Name = "GlassComposite",
                Mode = CanvasComposite.SourceOver,
            };

            if (tier == LiquidGlassMaterialTier.RefractiveGlass && tokens.IsWindowActive)
            {
                var saturationEffect = new SaturationEffect
                {
                    Name = "GlassSaturation",
                    Saturation = tokens.Saturation,
                    Source = blurEffect,
                };
                compositeEffect.Sources.Add(saturationEffect);
                compositeEffect.Sources.Add(tintEffect);
            }
            else
            {
                compositeEffect.Sources.Add(blurEffect);
                compositeEffect.Sources.Add(tintEffect);
            }

            _effectFactory = compositor.CreateEffectFactory(compositeEffect);
            _effectBrush = _effectFactory.CreateBrush();
            _backdropBrush = compositor.CreateBackdropBrush();
            _effectBrush.SetSourceParameter(BackdropSourceName, _backdropBrush);
            createdBrush = _effectBrush;
            return true;
        }
        catch
        {
            DisposeCompositionResources();
            return false;
        }
    }

    private void UpdateActiveState(LiquidGlassMaterialTier tier, LiquidGlassMaterialTokens tokens)
    {
        bool changed = _activeTier != tier;
        _activeTier = tier;
        _activeTokens = tokens;
        if (changed)
        {
            TierChanged?.Invoke(this, tier);
        }
    }

    private void SubscribeUiSettings()
    {
        if (_uiSettings is not null)
        {
            return;
        }

        try
        {
            _uiSettings = new UISettings();
            _uiSettings.AdvancedEffectsEnabledChanged += OnUiSettingsChanged;
            _uiSettings.ColorValuesChanged += OnUiSettingsChanged;
        }
        catch
        {
            _uiSettings = null;
        }
    }

    private void UnsubscribeUiSettings()
    {
        if (_uiSettings is null)
        {
            return;
        }

        try
        {
            _uiSettings.AdvancedEffectsEnabledChanged -= OnUiSettingsChanged;
            _uiSettings.ColorValuesChanged -= OnUiSettingsChanged;
        }
        catch
        {
            // Ignore teardown errors if the OS view host has already closed.
        }

        _uiSettings = null;
    }

    private void OnUiSettingsChanged(UISettings sender, object args)
    {
        // UISettings events fire on background threads; marshal strictly to the UI thread.
        DispatcherQueue? queue = _dispatcherQueue;
        if (queue is null)
        {
            return;
        }

        queue.TryEnqueue(() =>
        {
            if (!_isConnected)
            {
                return;
            }

            RebuildCompositionBrush();
        });
    }

    private void DisposeCompositionResources()
    {
        try
        {
            CompositionBrush = null;
        }
        catch
        {
            // Ignore during shutdown/disconnect.
        }

        _effectBrush?.Dispose();
        _effectBrush = null;

        _effectFactory?.Dispose();
        _effectFactory = null;

        _backdropBrush?.Dispose();
        _backdropBrush = null;

        _solidBrush?.Dispose();
        _solidBrush = null;
    }
}
