namespace Mumbo.Core.Services;

/// <summary>Persists user update preferences under <c>%LocalAppData%\Mumbo\update-settings.json</c>.</summary>
public interface IAppUpdatePreferenceStore
{
    AppUpdatePreferences Load();

    void Save(AppUpdatePreferences preferences);
}

/// <summary>HTTPS-only transport abstraction for offline-testable manifest and artifact fetches.</summary>
public interface IAppUpdateTransport
{
    Task<string> FetchManifestAsync(
        Uri manifestUri,
        long maxBytes,
        CancellationToken cancellationToken = default);

    Task DownloadArtifactAsync(
        Uri artifactUri,
        string destinationPath,
        long expectedSizeBytes,
        IProgress<UpdateDownloadProgress>? progress = null,
        CancellationToken cancellationToken = default);
}

/// <summary>Platform installer abstraction for staged verification, extraction, fallback, and swap-relaunch.</summary>
public interface IAppUpdateInstaller
{
    /// <summary>Returns the private staging path where the downloaded archive should be written.</summary>
    string GetStagingArchivePath(string version, string filename);

    /// <summary>Returns <see langword="true"/> when the application install directory can be updated without elevation.</summary>
    bool CanWriteInstallDirectory(string installDirectory);

    /// <summary>
    /// Verifies exact byte size + 64-hex SHA-256 (deleting the archive immediately on failure),
    /// validates and extracts the ZIP safely, or preserves the verified ZIP in a fallback folder
    /// when the install directory is read-only.
    /// </summary>
    Task<StagedUpdateResult> VerifyAndStageAsync(
        string archivePath,
        UpdateManifest manifest,
        UpdateArtifact artifact,
        CancellationToken cancellationToken = default);

    /// <summary>
    /// Launches a detached swap-and-relaunch helper that waits for the current process PID to exit,
    /// backs up the install directory, swaps only install-directory files (never touching user data),
    /// rolls back on error, and relaunches <c>Mumbo.Windows.exe</c>.
    /// </summary>
    void LaunchSwapAndRelaunch(StagedUpdateResult stagedUpdate, int currentProcessId);

    /// <summary>Deletes a staged file or directory best-effort without throwing.</summary>
    void CleanupPath(string? path);
}

/// <summary>Contract for the offline-testable Windows in-app update service.</summary>
public interface IAppUpdateService
{
    event EventHandler<AppUpdateState>? StateChanged;

    AppUpdateState State { get; }

    AppUpdatePreferences Preferences { get; }

    string CurrentVersion { get; }

    void UpdatePreferences(AppUpdatePreferences preferences);

    bool ShouldRunAutomaticCheck(DateTimeOffset? nowUtc = null);

    Uri ResolveManifestUri(UpdateChannel? channel = null, string? customManifestUrl = null);

    Task<AppUpdateState> CheckForUpdatesAsync(
        bool manual,
        bool isVoiceActive,
        CancellationToken cancellationToken = default);

    Task<AppUpdateState> DownloadAndStageUpdateAsync(
        bool isVoiceActive,
        CancellationToken cancellationToken = default);

    Task ApplyPreparedUpdateAsync(
        bool isVoiceActive,
        bool userConfirmedInterruptingCall = false,
        CancellationToken cancellationToken = default);

    void UpdateActiveCallState(bool isVoiceActive);

    void SkipVersion(string version);

    void ClearSkippedVersion();

    void CancelActiveOperation();
}
