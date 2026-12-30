using Mumbo.Core.Services;
using WinRT.Interop;

namespace Mumbo.Windows.Services;

/// <summary>Result of a 1-click redacted diagnostic bundle export operation.</summary>
public sealed record DiagnosticExportResult(
    bool Succeeded,
    bool WasCanceled,
    bool UsedFallbackPath,
    string? FilePath,
    string? ErrorMessage);

/// <summary>
/// Shared WinUI 3 <c>FileSavePicker</c> helper (with safe fallback to
/// <c>%LOCALAPPDATA%\Mumbo\logs\mumbo-diagnostics-redacted.json</c>) used by both
/// <c>PreferencesView</c> (About → Diagnostics) and <c>SafeModeRecoveryDialog</c>.
/// </summary>
public static class DiagnosticExportHelper
{
    public static async Task<DiagnosticExportResult> ExportAsync(
        DiagnosticBundleRequest request,
        nint windowHandle)
    {
        ArgumentNullException.ThrowIfNull(request);

        string? selectedPath = null;
        bool pickerAttempted = false;
        bool pickerFailed = false;

        if (windowHandle != nint.Zero)
        {
            pickerAttempted = true;
            try
            {
                var picker = new global::Windows.Storage.Pickers.FileSavePicker
                {
                    SuggestedStartLocation = global::Windows.Storage.Pickers.PickerLocationId.DocumentsLibrary,
                    SuggestedFileName = Path.GetFileNameWithoutExtension(DiagnosticBundleExporter.DefaultBundleFileName),
                };
                picker.FileTypeChoices.Add(
                    AppUpdateLocalization.Get("DiagnosticsBundleFileTypeLabel"),
                    new List<string> { ".json" });
                InitializeWithWindow.Initialize(picker, windowHandle);

                global::Windows.Storage.StorageFile? file = await picker.PickSaveFileAsync();
                if (file is null)
                {
                    return new DiagnosticExportResult(
                        Succeeded: false,
                        WasCanceled: true,
                        UsedFallbackPath: false,
                        FilePath: null,
                        ErrorMessage: null);
                }

                selectedPath = file.Path;
            }
            catch
            {
                pickerFailed = true;
            }
        }

        bool usedFallback = false;
        string targetPath = selectedPath ?? string.Empty;
        if (string.IsNullOrWhiteSpace(targetPath))
        {
            usedFallback = pickerAttempted && pickerFailed || windowHandle == nint.Zero;
            targetPath = Path.Combine(
                CrashLogWriter.GetDefaultLogDirectory(),
                DiagnosticBundleExporter.DefaultBundleFileName);
        }

        try
        {
            await Task.Run(() => DiagnosticBundleExporter.WriteBundleToFile(targetPath, request));
            return new DiagnosticExportResult(
                Succeeded: true,
                WasCanceled: false,
                UsedFallbackPath: usedFallback,
                FilePath: targetPath,
                ErrorMessage: null);
        }
        catch (Exception ex)
        {
            return new DiagnosticExportResult(
                Succeeded: false,
                WasCanceled: false,
                UsedFallbackPath: usedFallback,
                FilePath: null,
                ErrorMessage: DiagnosticRedactor.DoubleRedact(ex.Message));
        }
    }
}
