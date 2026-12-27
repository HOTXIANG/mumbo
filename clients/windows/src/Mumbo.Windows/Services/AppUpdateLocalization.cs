using System.Globalization;
using Microsoft.Windows.ApplicationModel.Resources;

namespace Mumbo.Windows.Services;

/// <summary>
/// Bilingual (<c>en-US</c> and <c>zh-CN</c>/<c>zh-Hans</c>) string resolver for the
/// Windows About Updates UI. Reads WinUI 3 <c>Resources.resw</c> entries when available
/// and falls back cleanly to built-in strings on unpackaged or constrained hosts.
/// </summary>
public static class AppUpdateLocalization
{
    private static readonly IReadOnlyDictionary<string, string> EnStrings =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["UpdateSectionTitle"] = "Updates",
            ["UpdateStatusLabel"] = "Status",
            ["UpdateNeverChecked"] = "Never checked",
            ["UpdateLastCheckedPrefix"] = "Last checked",
            ["UpdateReadyToCheck"] = "Automatic checks enabled or ready to check manually.",
            ["UpdateChecking"] = "Checking for updates…",
            ["UpdateUpToDate"] = "Mumbo is up to date",
            ["UpdateAvailable"] = "Update available",
            ["UpdateRequired"] = "Required update available",
            ["UpdateRequiredBadge"] = "Required",
            ["UpdateDownloading"] = "Downloading update…",
            ["UpdateVerifying"] = "Verifying SHA-256 checksum…",
            ["UpdateReadyToInstall"] = "Update ready to install",
            ["UpdateReadyPausedForCall"] = "Update ready (paused for active call)",
            ["UpdateFallbackReady"] = "Verified ZIP saved — install folder is read-only",
            ["UpdateFailed"] = "Update failed",
            ["UpdateChannelLabel"] = "Update Channel",
            ["UpdateChannelStable"] = "Stable",
            ["UpdateChannelPreview"] = "Preview",
            ["UpdateCheckButton"] = "Check for Updates…",
            ["UpdateCheckingButton"] = "Checking…",
            ["UpdateDownloadButton"] = "Download Update",
            ["UpdateDownloadInstallButton"] = "Download & Install",
            ["UpdateRestartButton"] = "Restart to Update",
            ["UpdateRestartAfterCallButton"] = "Install After Call",
            ["UpdateRestartInterruptButton"] = "Restart & Interrupt Call",
            ["UpdateSkipVersionButton"] = "Skip This Version",
            ["UpdateOpenDownloadFolderButton"] = "Open Download Folder",
            ["UpdateOpenReleaseNotesButton"] = "Open Release Notes",
            ["UpdateAutoCheckToggle"] = "Automatically check for updates",
            ["UpdateCustomMirrorLabel"] = "Custom Manifest or Mirror URL (Optional HTTPS)",
            ["UpdateCustomMirrorPlaceholder"] = "https://mirror.example.invalid/mumbo/update-manifest.json",
            ["UpdateApplyButton"] = "Apply",
            ["UpdateResetButton"] = "Reset",
            ["UpdateClearButton"] = "Clear",
            ["UpdateSkippedVersionPrefix"] = "Skipped version",
            ["UpdateReleaseNotesHeader"] = "Release Notes",
            ["UpdateActiveCallBanner"] = "Voice call in progress — update will not restart automatically.",
            ["UpdateReadOnlyFallbackBanner"] = "This install directory is read-only. Your verified update ZIP was saved to a writable folder without requiring administrator elevation.",
            ["UpdateCustomMirrorError"] = "Manifest URL must start with https:// and contain no embedded credentials or whitespace.",
            ["UpdateSha256VerifiedPrefix"] = "SHA-256 verified",
        };

    private static readonly IReadOnlyDictionary<string, string> ZhStrings =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["UpdateSectionTitle"] = "软件更新",
            ["UpdateStatusLabel"] = "状态",
            ["UpdateNeverChecked"] = "从未检查",
            ["UpdateLastCheckedPrefix"] = "上次检查",
            ["UpdateReadyToCheck"] = "已启用自动检查，或可随时手动检查。",
            ["UpdateChecking"] = "正在检查更新…",
            ["UpdateUpToDate"] = "Mumbo 已是最新版本",
            ["UpdateAvailable"] = "有可用更新",
            ["UpdateRequired"] = "有必需更新可用",
            ["UpdateRequiredBadge"] = "必需",
            ["UpdateDownloading"] = "正在下载更新…",
            ["UpdateVerifying"] = "正在校验 SHA-256 摘要…",
            ["UpdateReadyToInstall"] = "更新已就绪，可重启安装",
            ["UpdateReadyPausedForCall"] = "更新已就绪（通话中已暂停自动重启）",
            ["UpdateFallbackReady"] = "已验证压缩包已保存（安装目录只读）",
            ["UpdateFailed"] = "更新失败",
            ["UpdateChannelLabel"] = "更新频道",
            ["UpdateChannelStable"] = "稳定版",
            ["UpdateChannelPreview"] = "预览版",
            ["UpdateCheckButton"] = "检查更新…",
            ["UpdateCheckingButton"] = "正在检查…",
            ["UpdateDownloadButton"] = "下载更新",
            ["UpdateDownloadInstallButton"] = "下载并安装",
            ["UpdateRestartButton"] = "重启以更新",
            ["UpdateRestartAfterCallButton"] = "通话结束后安装",
            ["UpdateRestartInterruptButton"] = "中断通话并重启",
            ["UpdateSkipVersionButton"] = "跳过此版本",
            ["UpdateOpenDownloadFolderButton"] = "打开下载文件夹",
            ["UpdateOpenReleaseNotesButton"] = "打开发布说明",
            ["UpdateAutoCheckToggle"] = "自动检查更新",
            ["UpdateCustomMirrorLabel"] = "自定义清单或镜像 URL（可选 HTTPS）",
            ["UpdateCustomMirrorPlaceholder"] = "https://mirror.example.invalid/mumbo/update-manifest.json",
            ["UpdateApplyButton"] = "应用",
            ["UpdateResetButton"] = "重置",
            ["UpdateClearButton"] = "清除",
            ["UpdateSkippedVersionPrefix"] = "已跳过版本",
            ["UpdateReleaseNotesHeader"] = "更新说明",
            ["UpdateActiveCallBanner"] = "语音通话进行中 — 更新不会自动重启。",
            ["UpdateReadOnlyFallbackBanner"] = "当前安装目录为只读。已将校验通过的更新压缩包保存到可写文件夹，无需管理员提权。",
            ["UpdateCustomMirrorError"] = "清单 URL 必须以 https:// 开头，且不能包含内嵌凭据或空白字符。",
            ["UpdateSha256VerifiedPrefix"] = "SHA-256 已校验",
        };

    private static ResourceLoader? _loader;
    private static bool _loaderInitialized;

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

        bool isZh = CultureInfo.CurrentUICulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase);
        IReadOnlyDictionary<string, string> table = isZh ? ZhStrings : EnStrings;
        if (table.TryGetValue(key, out string? value))
        {
            return value;
        }

        return EnStrings.TryGetValue(key, out string? fallback) ? fallback : key;
    }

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
