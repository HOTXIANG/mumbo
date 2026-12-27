using System.Diagnostics;
using System.Globalization;
using System.IO.Compression;
using System.Text;
using Mumbo.Core.Interop;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Portable ZIP staged self-updater for Windows (<c>mumbo-windows-x64.zip</c>).
/// Verifies SHA-256 before extraction, rejects zip-slip/symlinks, preserves <c>%LocalAppData%\Mumbo</c>,
/// falls back gracefully when the install directory is read-only (no UAC), and swaps via a detached
/// PowerShell helper using strictly typed <see cref="ProcessStartInfo.ArgumentList"/> parameters.
/// </summary>
public sealed class WindowsUpdateInstaller : IAppUpdateInstaller
{
    private const string SwapScriptFileName = "apply-update.ps1";

    // Static script body — all paths are passed exclusively via typed ArgumentList parameters
    // to eliminate any possibility of command injection or unquoted path splitting.
    private static readonly string DetachedSwapScript = """
        param(
            [Parameter(Mandatory = $true)][int]$AppPid,
            [Parameter(Mandatory = $true)][string]$SourceDir,
            [Parameter(Mandatory = $true)][string]$InstallDir,
            [Parameter(Mandatory = $true)][string]$BackupDir,
            [Parameter(Mandatory = $true)][string]$StagingRoot,
            [Parameter(Mandatory = $true)][string]$ExeName,
            [Parameter(Mandatory = $true)][string]$LocalAppDataRoot
        )

        $ErrorActionPreference = 'Stop'

        function Normalize-Dir([string]$path) {
            return ([System.IO.Path]::GetFullPath($path)).TrimEnd('\', '/')
        }

        $srcFull = Normalize-Dir $SourceDir
        $dstFull = Normalize-Dir $InstallDir
        $bakFull = Normalize-Dir $BackupDir
        $stgFull = Normalize-Dir $StagingRoot
        $dataFull = Normalize-Dir $LocalAppDataRoot

        if ($dstFull -eq $dataFull -or $dstFull.StartsWith($dataFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            exit 2
        }
        if ($srcFull -eq $dstFull -or $bakFull -eq $dstFull) {
            exit 3
        }

        $deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline) {
            $proc = Get-Process -Id $AppPid -ErrorAction SilentlyContinue
            if ($null -eq $proc) {
                break
            }
            Start-Sleep -Milliseconds 250
        }

        $stillRunning = Get-Process -Id $AppPid -ErrorAction SilentlyContinue
        if ($null -ne $stillRunning) {
            exit 4
        }

        $exeCandidate = Join-Path $srcFull $ExeName
        if (-not (Test-Path -LiteralPath $exeCandidate -PathType Leaf)) {
            exit 5
        }

        if (Test-Path -LiteralPath $bakFull) {
            Remove-Item -LiteralPath $bakFull -Recurse -Force
        }
        New-Item -ItemType Directory -Path $bakFull -Force | Out-Null

        try {
            Get-ChildItem -LiteralPath $dstFull -Force | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $bakFull $_.Name) -Recurse -Force
            }

            Get-ChildItem -LiteralPath $srcFull -Force | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $dstFull $_.Name) -Recurse -Force
            }
        }
        catch {
            try {
                Get-ChildItem -LiteralPath $bakFull -Force | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $dstFull $_.Name) -Recurse -Force
                }
            }
            catch {
                # Rollback attempted best-effort.
            }
            exit 6
        }

        try {
            if (Test-Path -LiteralPath $bakFull) {
                Remove-Item -LiteralPath $bakFull -Recurse -Force
            }
            if (Test-Path -LiteralPath $stgFull) {
                Remove-Item -LiteralPath $stgFull -Recurse -Force
            }
        }
        catch {
            # Non-fatal cleanup failure.
        }

        $targetExe = Join-Path $dstFull $ExeName
        if (Test-Path -LiteralPath $targetExe -PathType Leaf) {
            Start-Process -FilePath $targetExe -WorkingDirectory $dstFull | Out-Null
        }
        exit 0
        """;

    private readonly string _localAppDataMumboDir;
    private readonly string _installDirectory;
    private readonly string _fallbackDownloadsRoot;

    public WindowsUpdateInstaller(
        string? installDirectory = null,
        string? localAppDataMumboDir = null,
        string? fallbackDownloadsRoot = null)
    {
        _installDirectory = string.IsNullOrWhiteSpace(installDirectory)
            ? AppContext.BaseDirectory
            : Path.GetFullPath(installDirectory);
        _localAppDataMumboDir = string.IsNullOrWhiteSpace(localAppDataMumboDir)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Mumbo")
            : Path.GetFullPath(localAppDataMumboDir);
        _fallbackDownloadsRoot = string.IsNullOrWhiteSpace(fallbackDownloadsRoot)
            ? Path.Combine(_localAppDataMumboDir, "updates", "downloads")
            : Path.GetFullPath(fallbackDownloadsRoot);
    }

    public string InstallDirectory => _installDirectory;

    public string GetStagingVersionDirectory(string version)
    {
        SemanticVersion parsed = SemanticVersion.Parse(version);
        string safeSegment = parsed.ToString().Replace('+', '_');
        return Path.Combine(_localAppDataMumboDir, "updates", "staging", safeSegment);
    }

    public string GetStagingArchivePath(string version, string filename)
    {
        if (!AppUpdateManifestValidator.IsValidSafeFilename(filename))
        {
            throw new AppUpdateException(AppUpdateErrorCode.ZipSlipRejected, "Update archive filename is not safe.");
        }

        string versionDir = GetStagingVersionDirectory(version);
        return Path.Combine(versionDir, filename);
    }

    public bool CanWriteInstallDirectory(string installDirectory)
    {
        if (string.IsNullOrWhiteSpace(installDirectory))
        {
            return false;
        }

        string fullDir;
        try
        {
            fullDir = Path.GetFullPath(installDirectory);
            if (!Directory.Exists(fullDir))
            {
                return false;
            }
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }

        string probePath = Path.Combine(fullDir, $".mumbo-write-probe-{Guid.NewGuid():N}.tmp");
        try
        {
            using (var stream = new FileStream(probePath, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                stream.WriteByte(0);
            }

            File.Delete(probePath);
            return true;
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException)
        {
            CleanupPath(probePath);
            return false;
        }
    }

    public async Task<StagedUpdateResult> VerifyAndStageAsync(
        string archivePath,
        UpdateManifest manifest,
        UpdateArtifact artifact,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(manifest);
        ArgumentNullException.ThrowIfNull(artifact);

        if (string.IsNullOrWhiteSpace(artifact.Filename)
            || !AppUpdateManifestValidator.IsValidSafeFilename(artifact.Filename))
        {
            CleanupPath(archivePath);
            throw new AppUpdateException(AppUpdateErrorCode.ZipSlipRejected, "Update artifact filename is invalid.");
        }

        if (string.IsNullOrWhiteSpace(artifact.Sha256)
            || !AppUpdateManifestValidator.IsValidSha256Hex(artifact.Sha256))
        {
            CleanupPath(archivePath);
            throw new AppUpdateException(AppUpdateErrorCode.ChecksumInvalid, "Manifest SHA-256 digest is missing or invalid.");
        }

        if (artifact.SizeBytes is not long expectedSize
            || expectedSize < 1
            || expectedSize > AppUpdateManifestValidator.MaxArtifactBytes)
        {
            CleanupPath(archivePath);
            throw new AppUpdateException(AppUpdateErrorCode.SizeMismatch, "Manifest artifact size is missing or out of range.");
        }

        try
        {
            await VerifyArchiveIntegrityAsync(archivePath, expectedSize, artifact.Sha256, cancellationToken)
                .ConfigureAwait(false);

            // Validate ZIP structure before deciding fallback vs extract so corrupt/malicious
            // archives are never persisted to the fallback folder either.
            using (ZipArchive zip = ZipFile.OpenRead(archivePath))
            {
                _ = ZipArchiveSafetyValidator.ValidateEntries(
                    zip,
                    Path.Combine(GetStagingVersionDirectory(manifest.Version), "payload"),
                    requireMainExecutable: true);
            }
        }
        catch
        {
            CleanupPath(archivePath);
            throw;
        }

        if (!CanWriteInstallDirectory(_installDirectory))
        {
            Directory.CreateDirectory(_fallbackDownloadsRoot);
            string fallbackZipPath = Path.Combine(_fallbackDownloadsRoot, artifact.Filename);
            File.Copy(archivePath, fallbackZipPath, overwrite: true);
            CleanupPath(archivePath);
            return new StagedUpdateResult(
                IsFallbackReadOnly: true,
                ArchivePath: fallbackZipPath,
                ExtractedDirectory: null,
                FallbackDirectory: _fallbackDownloadsRoot,
                VerifiedSha256: artifact.Sha256);
        }

        string extractDir = Path.Combine(GetStagingVersionDirectory(manifest.Version), "payload");
        try
        {
            ZipArchiveSafetyValidator.ExtractSafely(
                archivePath,
                extractDir,
                requireMainExecutable: true,
                cancellationToken: cancellationToken);
        }
        catch
        {
            CleanupPath(archivePath);
            CleanupPath(extractDir);
            throw;
        }

        return new StagedUpdateResult(
            IsFallbackReadOnly: false,
            ArchivePath: archivePath,
            ExtractedDirectory: extractDir,
            FallbackDirectory: null,
            VerifiedSha256: artifact.Sha256);
    }

    public void LaunchSwapAndRelaunch(StagedUpdateResult stagedUpdate, int currentProcessId)
    {
        ArgumentNullException.ThrowIfNull(stagedUpdate);
        if (stagedUpdate.IsFallbackReadOnly || string.IsNullOrWhiteSpace(stagedUpdate.ExtractedDirectory))
        {
            throw new AppUpdateException(AppUpdateErrorCode.StagingError, "Cannot launch self-updater for a read-only fallback package.");
        }

        string sourceDir = Path.GetFullPath(stagedUpdate.ExtractedDirectory);
        string stagingRoot = Path.GetDirectoryName(sourceDir)
            ?? throw new AppUpdateException(AppUpdateErrorCode.StagingError, "Invalid staging directory layout.");
        string backupDir = Path.Combine(stagingRoot, "backup");
        string scriptPath = Path.Combine(stagingRoot, SwapScriptFileName);

        string exePath = Path.Combine(sourceDir, ZipArchiveSafetyValidator.ExpectedExecutableName);
        if (!File.Exists(exePath))
        {
            throw new AppUpdateException(AppUpdateErrorCode.MissingExecutable, "Staged update is missing Mumbo.Windows.exe.");
        }

        File.WriteAllText(scriptPath, DetachedSwapScript, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));

        string powerShellPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.System),
            "WindowsPowerShell",
            "v1.0",
            "powershell.exe");
        if (!File.Exists(powerShellPath))
        {
            powerShellPath = "powershell.exe";
        }

        var startInfo = new ProcessStartInfo
        {
            FileName = powerShellPath,
            UseShellExecute = false,
            CreateNoWindow = true,
            WindowStyle = ProcessWindowStyle.Hidden,
        };
        startInfo.ArgumentList.Add("-NoProfile");
        startInfo.ArgumentList.Add("-NonInteractive");
        startInfo.ArgumentList.Add("-ExecutionPolicy");
        startInfo.ArgumentList.Add("Bypass");
        startInfo.ArgumentList.Add("-File");
        startInfo.ArgumentList.Add(scriptPath);
        startInfo.ArgumentList.Add("-AppPid");
        startInfo.ArgumentList.Add(currentProcessId.ToString(CultureInfo.InvariantCulture));
        startInfo.ArgumentList.Add("-SourceDir");
        startInfo.ArgumentList.Add(sourceDir);
        startInfo.ArgumentList.Add("-InstallDir");
        startInfo.ArgumentList.Add(_installDirectory);
        startInfo.ArgumentList.Add("-BackupDir");
        startInfo.ArgumentList.Add(backupDir);
        startInfo.ArgumentList.Add("-StagingRoot");
        startInfo.ArgumentList.Add(stagingRoot);
        startInfo.ArgumentList.Add("-ExeName");
        startInfo.ArgumentList.Add(ZipArchiveSafetyValidator.ExpectedExecutableName);
        startInfo.ArgumentList.Add("-LocalAppDataRoot");
        startInfo.ArgumentList.Add(_localAppDataMumboDir);

        try
        {
            using Process? started = Process.Start(startInfo);
            if (started is null)
            {
                throw new AppUpdateException(AppUpdateErrorCode.InstallLaunchFailed, "Failed to start detached update helper.");
            }
        }
        catch (Exception ex) when (ex is not AppUpdateException)
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.InstallLaunchFailed,
                "Failed to launch detached update helper.",
                ex);
        }
    }

    public void CleanupPath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return;
        }

        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
            else if (Directory.Exists(path))
            {
                Directory.Delete(path, recursive: true);
            }
        }
        catch
        {
            // Best-effort staging cleanup.
        }
    }

    private static async Task VerifyArchiveIntegrityAsync(
        string archivePath,
        long expectedSizeBytes,
        string expectedSha256Hex,
        CancellationToken cancellationToken)
    {
        try
        {
            int status = MumboCoreNative.VerifyUpdateArtifactFile(
                archivePath,
                unchecked((ulong)expectedSizeBytes),
                expectedSha256Hex);
            switch (status)
            {
                case MumboCoreNative.CoreOk:
                    return;
                case MumboCoreNative.CoreErrChecksum:
                    throw new AppUpdateException(
                        AppUpdateErrorCode.ChecksumMismatch,
                        "SHA-256 checksum verification failed. The downloaded archive was deleted.");
                case MumboCoreNative.CoreErrInvalidInput:
                    throw new AppUpdateException(
                        AppUpdateErrorCode.ChecksumInvalid,
                        "Manifest checksum or archive metadata is invalid.");
                case MumboCoreNative.CoreErrNotFound:
                    throw new AppUpdateException(
                        AppUpdateErrorCode.StagingError,
                        "Downloaded update archive is missing.");
                default:
                    throw new AppUpdateException(
                        AppUpdateErrorCode.StagingError,
                        "Failed to verify downloaded update archive.");
            }
        }
        catch (DllNotFoundException)
        {
            // Fall back to constant-time managed verification when native mumbo_core.dll is unavailable.
            await AppUpdateManifestValidator
                .VerifyFileSizeAndSha256Async(archivePath, expectedSizeBytes, expectedSha256Hex, cancellationToken)
                .ConfigureAwait(false);
        }
    }
}
