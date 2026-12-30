using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows.Views;

/// <summary>Decision returned by <see cref="SafeModeRecoveryDialog"/>.</summary>
public enum SafeModeRecoveryChoice
{
    None = 0,
    StartInSafeMode = 1,
    ContinueNormally = 2,
}

/// <summary>
/// WinUI 3 Safe Mode Recovery dialog faithfully replicating the Apple-first benchmark
/// (<c>docs/ui-reference/reliability-and-ota-diagnostics/README.md</c>):
/// displays crash-loop count, redacted last-crash summary, DPAPI credential safety reassurance,
/// utility actions (Export Redacted Diagnostics, Check for Updates), and decision CTAs
/// (Continue Normally vs Disable Optional Plugins / Safe Mode).
/// </summary>
public sealed partial class SafeModeRecoveryDialog : ContentDialog
{
    private readonly StartupCrashGuardSnapshot _snapshot;
    private readonly CrashLogWriter _crashLogWriter;
    private readonly bool _audioRackActive;
    private readonly Func<Task<DiagnosticExportResult>>? _exportDiagnosticsAsync;
    private readonly Func<Task<string>>? _checkForUpdatesAsync;
    private bool _decisionMade;

    public SafeModeRecoveryDialog(
        StartupCrashGuardSnapshot snapshot,
        CrashLogWriter crashLogWriter,
        bool audioRackActive,
        Func<Task<DiagnosticExportResult>>? exportDiagnosticsAsync = null,
        Func<Task<string>>? checkForUpdatesAsync = null)
    {
        _snapshot = snapshot ?? throw new ArgumentNullException(nameof(snapshot));
        _crashLogWriter = crashLogWriter ?? throw new ArgumentNullException(nameof(crashLogWriter));
        _audioRackActive = audioRackActive;
        _exportDiagnosticsAsync = exportDiagnosticsAsync;
        _checkForUpdatesAsync = checkForUpdatesAsync;

        InitializeComponent();
        ApplyLocalization();
        PopulateRecoveryDetails();
        PopulateCrashBreadcrumb(_crashLogWriter.TryReadLastCrashBreadcrumb(CrashLogWriter.DefaultMaxPreviewFrames));
    }

    public SafeModeRecoveryChoice Choice { get; private set; } = SafeModeRecoveryChoice.None;

    private void ApplyLocalization()
    {
        TitleText.Text = AppUpdateLocalization.Get("SafeModeTitle");
        RecoveryBadgeText.Text = AppUpdateLocalization.Get("SafeModeBadge");
        SubtitleText.Text = AppUpdateLocalization.Get("SafeModeSubtitle");
        ExplanationText.Text = AppUpdateLocalization.Get("SafeModeExplanation");
        CredentialsPreservedText.Text = AppUpdateLocalization.Get("SafeModeCredentialsPreserved");
        LastCrashHeaderText.Text = AppUpdateLocalization.Get("SafeModeLastCrashHeader");
        ClearCrashButton.Content = AppUpdateLocalization.Get("UpdateClearButton");
        ExportDiagnosticsButton.Content = AppUpdateLocalization.Get("DiagnosticsExportButton");
        CheckForUpdatesButton.Content = AppUpdateLocalization.Get("UpdateCheckButton");
        ContinueNormallyButton.Content = AppUpdateLocalization.Get("SafeModeContinueButton");
        StartSafeModeButton.Content = AppUpdateLocalization.Get("SafeModeEnterButton");
    }

    private void PopulateRecoveryDetails()
    {
        string format = AppUpdateLocalization.Get("SafeModeCrashLoopReasonFormat");
        ReasonSummaryText.Text = string.Format(
            CultureInfo.CurrentCulture,
            format,
            Math.Max(1, _snapshot.ConsecutiveUncleanExits),
            Math.Max(1, _snapshot.StabilityWindowSeconds));

        if (_audioRackActive)
        {
            AudioRackReasonText.Text = AppUpdateLocalization.Get("SafeModeAudioRackReason");
            AudioRackReasonText.Visibility = Visibility.Visible;
        }
        else
        {
            AudioRackReasonText.Visibility = Visibility.Collapsed;
        }
    }

    private void PopulateCrashBreadcrumb(CrashBreadcrumbSummary? breadcrumb)
    {
        if (breadcrumb is null)
        {
            CrashBreadcrumbCard.Visibility = Visibility.Collapsed;
            CrashSummaryText.Text = string.Empty;
            CrashStackPreviewText.Text = string.Empty;
            CrashStackPreviewText.Visibility = Visibility.Collapsed;
            return;
        }

        string safeHeader = string.IsNullOrWhiteSpace(breadcrumb.Timestamp)
            ? $"{breadcrumb.Source}: {breadcrumb.Summary}"
            : $"[{breadcrumb.Timestamp}] {breadcrumb.Source}: {breadcrumb.Summary}";
        CrashSummaryText.Text = DiagnosticRedactor.DoubleRedact(safeHeader);

        if (breadcrumb.CallStackLines.Count > 0)
        {
            CrashStackPreviewText.Text = string.Join(
                Environment.NewLine,
                breadcrumb.CallStackLines.Select(DiagnosticRedactor.DoubleRedact));
            CrashStackPreviewText.Visibility = Visibility.Visible;
        }
        else
        {
            CrashStackPreviewText.Text = string.Empty;
            CrashStackPreviewText.Visibility = Visibility.Collapsed;
        }

        CrashBreadcrumbCard.Visibility = Visibility.Visible;
    }

    private void ClearCrashButton_Click(object sender, RoutedEventArgs e)
    {
        _crashLogWriter.TryClear();
        PopulateCrashBreadcrumb(null);
    }

    private async void ExportDiagnosticsButton_Click(object sender, RoutedEventArgs e)
    {
        if (_exportDiagnosticsAsync is null)
        {
            return;
        }

        ExportDiagnosticsButton.IsEnabled = false;
        try
        {
            DiagnosticExportResult result = await _exportDiagnosticsAsync();
            if (result.WasCanceled)
            {
                return;
            }

            if (result.Succeeded && !string.IsNullOrWhiteSpace(result.FilePath))
            {
                UtilityStatusText.Text = result.UsedFallbackPath
                    ? $"{AppUpdateLocalization.Get("DiagnosticsExportFallbackNotice")} ({result.FilePath})"
                    : $"{AppUpdateLocalization.Get("DiagnosticsExportSucceededPrefix")}: {result.FilePath}";
            }
            else
            {
                UtilityStatusText.Text = string.IsNullOrWhiteSpace(result.ErrorMessage)
                    ? AppUpdateLocalization.Get("DiagnosticsExportFailed")
                    : $"{AppUpdateLocalization.Get("DiagnosticsExportFailed")} {result.ErrorMessage}";
            }

            UtilityStatusText.Visibility = Visibility.Visible;
        }
        catch (Exception ex)
        {
            UtilityStatusText.Text = $"{AppUpdateLocalization.Get("DiagnosticsExportFailed")} {DiagnosticRedactor.DoubleRedact(ex.Message)}";
            UtilityStatusText.Visibility = Visibility.Visible;
        }
        finally
        {
            ExportDiagnosticsButton.IsEnabled = true;
        }
    }

    private async void CheckForUpdatesButton_Click(object sender, RoutedEventArgs e)
    {
        if (_checkForUpdatesAsync is null)
        {
            return;
        }

        CheckForUpdatesButton.IsEnabled = false;
        CheckForUpdatesButton.Content = AppUpdateLocalization.Get("UpdateCheckingButton");
        try
        {
            string summary = await _checkForUpdatesAsync();
            UtilityStatusText.Text = DiagnosticRedactor.DoubleRedact(summary);
            UtilityStatusText.Visibility = Visibility.Visible;
        }
        catch (Exception ex)
        {
            UtilityStatusText.Text = DiagnosticRedactor.DoubleRedact(ex.Message);
            UtilityStatusText.Visibility = Visibility.Visible;
        }
        finally
        {
            CheckForUpdatesButton.Content = AppUpdateLocalization.Get("UpdateCheckButton");
            CheckForUpdatesButton.IsEnabled = true;
        }
    }

    private void ContinueNormallyButton_Click(object sender, RoutedEventArgs e)
    {
        Choice = SafeModeRecoveryChoice.ContinueNormally;
        _decisionMade = true;
        Hide();
    }

    private void StartSafeModeButton_Click(object sender, RoutedEventArgs e)
    {
        Choice = SafeModeRecoveryChoice.StartInSafeMode;
        _decisionMade = true;
        Hide();
    }

    private void OnDialogClosing(ContentDialog sender, ContentDialogClosingEventArgs args)
    {
        // Match Apple's `.interactiveDismissDisabled(true)`: require an explicit recovery decision.
        if (!_decisionMade)
        {
            args.Cancel = true;
        }
    }
}
