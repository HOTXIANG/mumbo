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
            ["SafeModeTitle"] = "Safe Mode Recovery",
            ["SafeModeBadge"] = "Recovery",
            ["SafeModeSubtitle"] = "Mumbo detected an unexpected startup interruption.",
            ["SafeModeCrashLoopReasonFormat"] = "Mumbo exited unexpectedly {0} times within {1} seconds of launch.",
            ["SafeModeAudioRackReason"] = "Audio Rack plugins were active during the previous session.",
            ["SafeModeExplanation"] = "Starting in Safe Mode disables optional audio plugins while preserving your saved racks, presets, and preferences.",
            ["SafeModeCredentialsPreserved"] = "Your saved account credentials protected by Windows DPAPI are preserved and will not be cleared.",
            ["SafeModeLastCrashHeader"] = "Last Crash Summary (Redacted)",
            ["SafeModeEnterButton"] = "Disable Optional Plugins / Safe Mode",
            ["SafeModeContinueButton"] = "Continue Normally",
            ["UpdateMandatoryTitle"] = "Required Security or Compatibility Update",
            ["UpdateMandatoryBodyPrefix"] = "Your installed version is below the minimum supported version",
            ["UpdateMandatoryBodySuffix"] = "Please update as soon as possible. This update is required and cannot be skipped.",
            ["UpdateMinSupportedLabel"] = "Minimum supported version",
            ["UpdateRemindAfterCallButton"] = "Remind After Call",
            ["UpdateCloseButton"] = "Close",
            ["UpdateActiveCallMandatoryNote"] = "Voice call in progress — you can download now. Your call will not be interrupted without your confirmation.",
            ["UpdateViewUpdateButton"] = "View Update…",
            ["DiagnosticsSectionTitle"] = "Diagnostics",
            ["DiagnosticsExportButton"] = "Export Redacted Diagnostics…",
            ["DiagnosticsExportDescription"] = "Export a double-redacted diagnostic bundle containing version, safe-mode state, update status, optional crash summary, and recent logs. Secrets, tokens, query strings, DM bodies, and peer IDs are removed.",
            ["DiagnosticsExportSucceededPrefix"] = "Redacted diagnostic bundle saved",
            ["DiagnosticsExportFailed"] = "Could not export diagnostic bundle.",
            ["DiagnosticsExportFallbackNotice"] = "File picker unavailable — saved redacted bundle to logs folder.",
            ["DiagnosticsBundleFileTypeLabel"] = "Mumbo Redacted Diagnostics",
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
            ["SafeModeTitle"] = "安全模式恢复",
            ["SafeModeBadge"] = "恢复",
            ["SafeModeSubtitle"] = "Mumbo 检测到启动过程发生意外中断。",
            ["SafeModeCrashLoopReasonFormat"] = "Mumbo 在启动后 {1} 秒内连续意外退出 {0} 次。",
            ["SafeModeAudioRackReason"] = "上次会话中音频插件机架处于启用状态。",
            ["SafeModeExplanation"] = "以安全模式启动将禁用可选音频插件，同时保留您已保存的音轨机架、预设与偏好设置。",
            ["SafeModeCredentialsPreserved"] = "您通过 Windows DPAPI 保护保存的账号凭据将被完整保留，不会被清除。",
            ["SafeModeLastCrashHeader"] = "上次崩溃摘要（已脱敏）",
            ["SafeModeEnterButton"] = "禁用可选插件 / 安全模式",
            ["SafeModeContinueButton"] = "正常继续",
            ["UpdateMandatoryTitle"] = "必需的安全或兼容性更新",
            ["UpdateMandatoryBodyPrefix"] = "您当前安装的版本低于最低支持版本",
            ["UpdateMandatoryBodySuffix"] = "请尽快更新。此更新为必需更新，无法跳过。",
            ["UpdateMinSupportedLabel"] = "最低支持版本",
            ["UpdateRemindAfterCallButton"] = "通话后提醒",
            ["UpdateCloseButton"] = "关闭",
            ["UpdateActiveCallMandatoryNote"] = "语音通话进行中 — 您可以立即下载；未经您确认，通话不会被中断。",
            ["UpdateViewUpdateButton"] = "查看更新…",
            ["DiagnosticsSectionTitle"] = "诊断",
            ["DiagnosticsExportButton"] = "导出脱敏诊断包…",
            ["DiagnosticsExportDescription"] = "导出双重脱敏诊断包，包含版本、安全模式状态、更新状态、可选崩溃摘要和近期日志。密钥、令牌、查询参数、私信正文与对端 ID 均已移除。",
            ["DiagnosticsExportSucceededPrefix"] = "已保存脱敏诊断包",
            ["DiagnosticsExportFailed"] = "无法导出脱敏诊断包。",
            ["DiagnosticsExportFallbackNotice"] = "文件选择器不可用 — 已将脱敏诊断包保存至日志目录。",
            ["DiagnosticsBundleFileTypeLabel"] = "Mumbo 脱敏诊断包",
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
