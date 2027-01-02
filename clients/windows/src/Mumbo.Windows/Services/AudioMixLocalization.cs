using System.Globalization;
using Microsoft.Windows.ApplicationModel.Resources;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Services;

/// <summary>
/// Bilingual (<c>en-US</c> and <c>zh-CN</c>/<c>zh-Hans</c>) string resolver for
/// ADR-0009 Server-Mixed Downlink Audio &amp; Per-User Split-Out UI.
/// Reads WinUI 3 <c>Resources.resw</c> entries when available and falls back cleanly
/// to built-in strings on unpackaged or constrained hosts.
/// </summary>
public static class AudioMixLocalization
{
    private static readonly IReadOnlyDictionary<string, string> EnStrings =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["AudioMixSectionTitle"] = "Downlink Audio",
            ["AudioMixModeLabel"] = "Downlink Audio Mode",
            ["AudioMixModeMixedDefault"] = "Server Mixed (Default)",
            ["AudioMixModeDirectPerUser"] = "Direct Per-User",
            ["AudioMixBadgeServerMix"] = "Server Mix",
            ["AudioMixBadgeSplitTrackLocalFx"] = "Split Track · Local FX",
            ["AudioMixOptionIndependentTrack"] = "Independent Track",
            ["AudioMixActionSplitTrack"] = "Split Track",
            ["AudioMixActionReturnToServerMix"] = "Return to Server Mix",
            ["AudioMixActionSwitchToServerMixed"] = "Switch to Server Mixed",
            ["AudioMixPerUserRoutingLabel"] = "Per-User Audio Routing",
            ["AudioMixSplitForLocalFxNote"] = "Split from server mix to apply local effects",
            ["AudioMixDirectOverrideHint"] = "Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users.",
            ["AudioMixFootnoteE2ee"] = "End-to-end encrypted channels always use Direct Per-User audio.",
            ["AudioMixFootnoteServerUnsupported"] = "This server does not advertise server-side audio mixing.",
            ["AudioMixFootnoteMixerUnavailable"] = "Server mixer is currently unavailable. Falling back to Direct Per-User audio.",
            ["AudioMixFootnoteMixed"] = "Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out.",
            ["AudioMixFootnoteDirect"] = "Subscribes to each remote speaker independently. Switches live in-room without reconnecting.",
            ["AudioMixDisableFxToReturnHint"] = "Disable or remove local effects to return to Server Mix.",
            ["AudioMixTrackInServerMixFxHint"] = "Track is in Server Mix — local effects apply once split out.",
            ["AudioMixSwitchingMode"] = "Switching downlink mode…",
            ["AudioMixReasonE2ee"] = "E2EE",
            ["AudioMixReasonMixerUnavailable"] = "Mixer Unavailable",
            ["AudioMixReasonClientOverride"] = "Client Override",
            ["AudioMixRemoteUsersHeading"] = "Remote Users",
            ["AudioMixA11yServerMix"] = "Server mix",
            ["AudioMixA11ySplitTrackLocalFx"] = "Split track, local effects",
        };

    private static readonly IReadOnlyDictionary<string, string> ZhStrings =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["AudioMixSectionTitle"] = "下行音频",
            ["AudioMixModeLabel"] = "下行音频模式",
            ["AudioMixModeMixedDefault"] = "服务端混音（默认）",
            ["AudioMixModeDirectPerUser"] = "逐人直连",
            ["AudioMixBadgeServerMix"] = "服务端混音",
            ["AudioMixBadgeSplitTrackLocalFx"] = "独立轨 · 本地音效",
            ["AudioMixOptionIndependentTrack"] = "独立音轨",
            ["AudioMixActionSplitTrack"] = "拆出独立轨",
            ["AudioMixActionReturnToServerMix"] = "回到服务端混音",
            ["AudioMixActionSwitchToServerMixed"] = "切换至服务端混音",
            ["AudioMixPerUserRoutingLabel"] = "单用户音频路由",
            ["AudioMixSplitForLocalFxNote"] = "已从服务端混音拆出以应用本地音效",
            ["AudioMixDirectOverrideHint"] = "你当前的默认模式为逐人直连（全部独立音轨）。将默认模式切换为服务端混音后，未拆轨用户将合并混音。",
            ["AudioMixFootnoteE2ee"] = "端到端加密频道始终使用逐人直连音频。",
            ["AudioMixFootnoteServerUnsupported"] = "此服务器未启用服务端混音能力。",
            ["AudioMixFootnoteMixerUnavailable"] = "服务端混音器当前不可用，已回退至逐人直连音频。",
            ["AudioMixFootnoteMixed"] = "接收单条 48 kHz 立体声服务端混音以降低带宽与 CPU 占用；启用单用户音效时会自动拆轨。",
            ["AudioMixFootnoteDirect"] = "独立订阅每位远端发言者音轨；房内实时切换无需重连。",
            ["AudioMixDisableFxToReturnHint"] = "停用或移除本地音效后即可回到服务端混音。",
            ["AudioMixTrackInServerMixFxHint"] = "当前处于服务端混音——拆轨后本地音效才会生效。",
            ["AudioMixSwitchingMode"] = "正在切换下行模式…",
            ["AudioMixReasonE2ee"] = "端到端加密",
            ["AudioMixReasonMixerUnavailable"] = "混音器不可用",
            ["AudioMixReasonClientOverride"] = "客户端覆盖",
            ["AudioMixRemoteUsersHeading"] = "远端用户",
            ["AudioMixA11yServerMix"] = "服务端混音",
            ["AudioMixA11ySplitTrackLocalFx"] = "独立轨，本地音效",
        };

    private static ResourceLoader? _loader;
    private static bool _loaderInitialized;

    public static bool IsChineseUiCulture =>
        CultureInfo.CurrentUICulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase);

    public static string Get(string key)
    {
        if (string.IsNullOrEmpty(key))
        {
            return string.Empty;
        }

        string? loaded = TryLoadFromResw(key);
        if (!string.IsNullOrEmpty(loaded))
        {
            return loaded;
        }

        IReadOnlyDictionary<string, string> table = IsChineseUiCulture ? ZhStrings : EnStrings;
        if (table.TryGetValue(key, out string? value))
        {
            return value;
        }

        return EnStrings.TryGetValue(key, out string? fallback) ? fallback : key;
    }

    public static string GetDisabledReasonFootnote(DownlinkAudioDisabledReason reason) => reason switch
    {
        DownlinkAudioDisabledReason.E2ee => Get("AudioMixFootnoteE2ee"),
        DownlinkAudioDisabledReason.ServerUnsupported => Get("AudioMixFootnoteServerUnsupported"),
        _ => Get("AudioMixFootnoteMixerUnavailable"),
    };

    public static string GetDisabledReasonGlyph(DownlinkAudioDisabledReason reason) => reason switch
    {
        DownlinkAudioDisabledReason.E2ee => "\uE72E", // Lock
        _ => "\uE7BA", // Warning
    };

    private static string? TryLoadFromResw(string key)
    {
        if (!_loaderInitialized)
        {
            _loaderInitialized = true;
            try
            {
                _loader = new ResourceLoader();
            }
            catch
            {
                _loader = null;
            }
        }

        if (_loader is null)
        {
            return null;
        }

        try
        {
            string val = _loader.GetString(key);
            return string.IsNullOrEmpty(val) ? null : val;
        }
        catch
        {
            return null;
        }
    }
}
