using System.Text.Json;
using System.Text.Json.Serialization;

namespace Mumbo.Core.Services;

/// <summary>Minimal JSON state persisted under <c>%LOCALAPPDATA%\Mumbo\startup-guard.json</c>.</summary>
public sealed record StartupCrashGuardState(
    [property: JsonPropertyName("schema_version")] int SchemaVersion = StartupCrashGuard.CurrentSchemaVersion,
    [property: JsonPropertyName("consecutive_unclean_exits")] int ConsecutiveUncleanExits = 0,
    [property: JsonPropertyName("pending_launch_started_at_utc")] DateTimeOffset? PendingLaunchStartedAtUtc = null,
    [property: JsonPropertyName("last_unclean_exit_at_utc")] DateTimeOffset? LastUncleanExitAtUtc = null,
    [property: JsonPropertyName("safe_mode_active")] bool SafeModeActive = false);

/// <summary>Immutable Safe Mode decision snapshot returned by <see cref="StartupCrashGuard"/>.</summary>
public sealed record StartupCrashGuardSnapshot(
    bool ShouldEnterSafeMode,
    bool SafeModeActive,
    int ConsecutiveUncleanExits,
    int Threshold,
    int StabilityWindowSeconds,
    DateTimeOffset? LastUncleanExitAtUtc)
{
    /// <summary>
    /// Security invariant: crash-loop recovery never deletes, clears, or modifies
    /// DPAPI-protected account credentials under <c>%LOCALAPPDATA%\Mumbo\auth-vault\</c>.
    /// </summary>
    public bool PreservesCredentials => true;
}

/// <summary>
/// Pure-.NET startup crash-loop guard aligned with the Apple-first benchmark
/// (<c>docs/ui-reference/reliability-and-ota-diagnostics/README.md</c>):
/// triggers Safe Mode recovery after <c>2</c> consecutive unclean exits within <c>15 s</c>,
/// resets after <c>&gt;= 15 s</c> stability or clean termination, tolerates corrupt state safely,
/// and never touches DPAPI credentials under <c>%LOCALAPPDATA%\Mumbo\auth-vault\</c>.
/// </summary>
public sealed class StartupCrashGuard
{
    public const int CurrentSchemaVersion = 1;
    public const int DefaultUncleanExitThreshold = 2;
    public const int MaxStoredUncleanExitCount = 100;
    public static readonly TimeSpan DefaultStabilityWindow = TimeSpan.FromSeconds(15);

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
    };

    private readonly string _stateFilePath;
    private readonly Func<DateTimeOffset> _nowProvider;
    private readonly object _gate = new();
    private StartupCrashGuardSnapshot _currentSnapshot;

    public StartupCrashGuard(
        string? stateFilePath = null,
        Func<DateTimeOffset>? nowProvider = null,
        int uncleanExitThreshold = DefaultUncleanExitThreshold,
        TimeSpan? stabilityWindow = null)
    {
        if (uncleanExitThreshold < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(uncleanExitThreshold), "Threshold must be at least 1.");
        }

        TimeSpan resolvedWindow = stabilityWindow ?? DefaultStabilityWindow;
        if (resolvedWindow <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(stabilityWindow), "Stability window must be positive.");
        }

        _stateFilePath = string.IsNullOrWhiteSpace(stateFilePath)
            ? GetDefaultStateFilePath()
            : stateFilePath;
        _nowProvider = nowProvider ?? (() => DateTimeOffset.UtcNow);
        UncleanExitThreshold = uncleanExitThreshold;
        StabilityWindow = resolvedWindow;
        _currentSnapshot = new StartupCrashGuardSnapshot(
            ShouldEnterSafeMode: false,
            SafeModeActive: false,
            ConsecutiveUncleanExits: 0,
            Threshold: UncleanExitThreshold,
            StabilityWindowSeconds: (int)Math.Max(1, Math.Round(StabilityWindow.TotalSeconds)),
            LastUncleanExitAtUtc: null);
    }

    public string StateFilePath => _stateFilePath;

    public int UncleanExitThreshold { get; }

    public TimeSpan StabilityWindow { get; }

    public StartupCrashGuardSnapshot CurrentSnapshot
    {
        get
        {
            lock (_gate)
            {
                return _currentSnapshot;
            }
        }
    }

    public static string GetDefaultStateFilePath() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "startup-guard.json");

    /// <summary>
    /// Evaluates whether the prior launch exited uncleanly within <see cref="StabilityWindow"/>,
    /// atomically records the new pending launch timestamp, and returns the Safe Mode decision.
    /// </summary>
    public StartupCrashGuardSnapshot RecordLaunch()
    {
        lock (_gate)
        {
            DateTimeOffset now = _nowProvider().ToUniversalTime();
            StartupCrashGuardState previous = LoadStateUnsafe();

            int previousCount = Math.Clamp(previous.ConsecutiveUncleanExits, 0, MaxStoredUncleanExitCount);
            int newCount = 0;
            DateTimeOffset? lastUncleanAt = null;

            if (previous.PendingLaunchStartedAtUtc is DateTimeOffset previousStart)
            {
                TimeSpan elapsed = now - previousStart.ToUniversalTime();
                if (elapsed >= TimeSpan.Zero && elapsed < StabilityWindow)
                {
                    newCount = Math.Min(previousCount + 1, MaxStoredUncleanExitCount);
                    lastUncleanAt = now;
                }
            }

            bool shouldEnterSafeMode = newCount >= UncleanExitThreshold;
            var nextState = new StartupCrashGuardState(
                SchemaVersion: CurrentSchemaVersion,
                ConsecutiveUncleanExits: newCount,
                PendingLaunchStartedAtUtc: now,
                LastUncleanExitAtUtc: lastUncleanAt,
                SafeModeActive: shouldEnterSafeMode);
            TrySaveStateUnsafe(nextState);

            _currentSnapshot = new StartupCrashGuardSnapshot(
                ShouldEnterSafeMode: shouldEnterSafeMode,
                SafeModeActive: shouldEnterSafeMode,
                ConsecutiveUncleanExits: newCount,
                Threshold: UncleanExitThreshold,
                StabilityWindowSeconds: (int)Math.Max(1, Math.Round(StabilityWindow.TotalSeconds)),
                LastUncleanExitAtUtc: lastUncleanAt);
            return _currentSnapshot;
        }
    }

    /// <summary>Marks the current launch stable (survived past <see cref="StabilityWindow"/>) and resets state.</summary>
    public void MarkLaunchStabilized()
    {
        lock (_gate)
        {
            ClearPendingAndResetUnsafe(keepSafeModeActiveInMemory: false);
        }
    }

    /// <summary>Records a graceful application exit and clears pending crash state.</summary>
    public void RecordCleanTermination()
    {
        lock (_gate)
        {
            ClearPendingAndResetUnsafe(keepSafeModeActiveInMemory: false);
        }
    }

    /// <summary>
    /// Resets the crash-loop counter and opens a fresh stability window when the user selects
    /// <c>Continue Normally</c> from the Safe Mode Recovery dialog.
    /// </summary>
    public void AcknowledgeAndResetForNormalLaunch()
    {
        lock (_gate)
        {
            DateTimeOffset now = _nowProvider().ToUniversalTime();
            var nextState = new StartupCrashGuardState(
                SchemaVersion: CurrentSchemaVersion,
                ConsecutiveUncleanExits: 0,
                PendingLaunchStartedAtUtc: now,
                LastUncleanExitAtUtc: null,
                SafeModeActive: false);
            TrySaveStateUnsafe(nextState);

            _currentSnapshot = new StartupCrashGuardSnapshot(
                ShouldEnterSafeMode: false,
                SafeModeActive: false,
                ConsecutiveUncleanExits: 0,
                Threshold: UncleanExitThreshold,
                StabilityWindowSeconds: (int)Math.Max(1, Math.Round(StabilityWindow.TotalSeconds)),
                LastUncleanExitAtUtc: null);
        }
    }

    /// <summary>
    /// Clears pending crash-loop state on disk so troubleshooting sessions do not re-trigger
    /// another recovery dialog on next launch, while keeping <c>SafeModeActive = true</c>
    /// in the active session snapshot for diagnostics.
    /// </summary>
    public void MarkSafeModeEntered()
    {
        lock (_gate)
        {
            ClearPendingAndResetUnsafe(keepSafeModeActiveInMemory: true);
        }
    }

    private void ClearPendingAndResetUnsafe(bool keepSafeModeActiveInMemory)
    {
        var nextState = new StartupCrashGuardState(
            SchemaVersion: CurrentSchemaVersion,
            ConsecutiveUncleanExits: 0,
            PendingLaunchStartedAtUtc: null,
            LastUncleanExitAtUtc: null,
            SafeModeActive: keepSafeModeActiveInMemory);
        TrySaveStateUnsafe(nextState);

        _currentSnapshot = _currentSnapshot with
        {
            ShouldEnterSafeMode = false,
            SafeModeActive = keepSafeModeActiveInMemory,
            ConsecutiveUncleanExits = keepSafeModeActiveInMemory ? _currentSnapshot.ConsecutiveUncleanExits : 0,
            LastUncleanExitAtUtc = keepSafeModeActiveInMemory ? _currentSnapshot.LastUncleanExitAtUtc : null,
        };
    }

    private StartupCrashGuardState LoadStateUnsafe()
    {
        try
        {
            if (!File.Exists(_stateFilePath))
            {
                return new StartupCrashGuardState();
            }

            string json = File.ReadAllText(_stateFilePath);
            if (string.IsNullOrWhiteSpace(json))
            {
                return new StartupCrashGuardState();
            }

            StartupCrashGuardState? loaded = JsonSerializer.Deserialize<StartupCrashGuardState>(json, JsonOptions);
            if (loaded is null || loaded.SchemaVersion != CurrentSchemaVersion)
            {
                return new StartupCrashGuardState();
            }

            return loaded;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or NotSupportedException)
        {
            return new StartupCrashGuardState();
        }
    }

    private void TrySaveStateUnsafe(StartupCrashGuardState state)
    {
        try
        {
            string? directory = Path.GetDirectoryName(_stateFilePath);
            if (!string.IsNullOrEmpty(directory))
            {
                Directory.CreateDirectory(directory);
            }

            string tempPath = _stateFilePath + ".tmp";
            string json = JsonSerializer.Serialize(state, JsonOptions);
            File.WriteAllText(tempPath, json);
            File.Move(tempPath, _stateFilePath, overwrite: true);
        }
        catch
        {
            // Never crash startup/shutdown if local state directory is temporarily unwritable.
        }
    }
}
