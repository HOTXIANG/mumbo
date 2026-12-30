using System.Globalization;
using System.Text;
using System.Text.Json.Serialization;

namespace Mumbo.Core.Services;

/// <summary>Bounded, double-redacted summary of the latest recorded crash entry.</summary>
public sealed record CrashBreadcrumbSummary(
    [property: JsonPropertyName("schema_version")] int SchemaVersion,
    [property: JsonPropertyName("timestamp")] string Timestamp,
    [property: JsonPropertyName("source")] string Source,
    [property: JsonPropertyName("summary")] string Summary,
    [property: JsonPropertyName("call_stack_lines")] IReadOnlyList<string> CallStackLines,
    [property: JsonPropertyName("truncated")] bool Truncated);

/// <summary>
/// Thread-safe, bounded, rotating writer for <c>%LOCALAPPDATA%\Mumbo\logs\crash.log</c>.
/// Every entry is scrubbed with <see cref="DiagnosticRedactor"/> before hitting disk, capped
/// to <see cref="MaxEntryBytes"/>, and rotated to <c>crash.log.1</c> at <see cref="MaxFileBytes"/>
/// (total on-disk budget <c>&lt;= 2 * MaxFileBytes</c>). Never throws from crash paths.
/// </summary>
public sealed class CrashLogWriter
{
    public const int DefaultMaxEntryBytes = 4 * 1024;
    public const int DefaultMaxFileBytes = 256 * 1024;
    public const int DefaultMaxTailBytes = 32 * 1024;
    public const int DefaultMaxPreviewFrames = 4;

    private readonly string _logFilePath;
    private readonly string _backupFilePath;
    private readonly Func<DateTimeOffset> _nowProvider;
    private readonly object _gate = new();

    public CrashLogWriter(
        string? logFilePath = null,
        int maxEntryBytes = DefaultMaxEntryBytes,
        int maxFileBytes = DefaultMaxFileBytes,
        Func<DateTimeOffset>? nowProvider = null)
    {
        if (maxEntryBytes < 256)
        {
            throw new ArgumentOutOfRangeException(nameof(maxEntryBytes), "Entry byte cap must be at least 256 bytes.");
        }

        if (maxFileBytes < maxEntryBytes)
        {
            throw new ArgumentOutOfRangeException(nameof(maxFileBytes), "File byte cap must be at least maxEntryBytes.");
        }

        _logFilePath = string.IsNullOrWhiteSpace(logFilePath)
            ? GetDefaultLogFilePath()
            : logFilePath;
        _backupFilePath = _logFilePath + ".1";
        MaxEntryBytes = maxEntryBytes;
        MaxFileBytes = maxFileBytes;
        _nowProvider = nowProvider ?? (() => DateTimeOffset.UtcNow);
    }

    public static CrashLogWriter Shared { get; } = new();

    public string LogFilePath => _logFilePath;

    public string BackupFilePath => _backupFilePath;

    public int MaxEntryBytes { get; }

    public int MaxFileBytes { get; }

    public static string GetDefaultLogDirectory() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "logs");

    public static string GetDefaultLogFilePath() =>
        Path.Combine(GetDefaultLogDirectory(), "crash.log");

    /// <summary>Redacts, bounds, rotates if needed, and appends an exception entry without throwing.</summary>
    public bool TryWriteException(string source, Exception? exception, string? fallbackMessage = null)
    {
        try
        {
            string formatted = DiagnosticRedactor.FormatRedactedException(
                source,
                exception,
                fallbackMessage,
                maxBytes: Math.Max(128, MaxEntryBytes - 96));
            return TryWritePreformattedBody(formatted);
        }
        catch
        {
            return false;
        }
    }

    /// <summary>Redacts, bounds, rotates if needed, and appends a diagnostic message without throwing.</summary>
    public bool TryWriteMessage(string source, string? message)
    {
        try
        {
            string safeSource = DiagnosticRedactor.Redact(string.IsNullOrWhiteSpace(source) ? "Diagnostic" : source.Trim());
            string safeMessage = DiagnosticRedactor.Redact(message ?? string.Empty);
            string body = string.IsNullOrEmpty(safeMessage) ? safeSource : $"{safeSource}: {safeMessage}";
            return TryWritePreformattedBody(body);
        }
        catch
        {
            return false;
        }
    }

    /// <summary>Reads a bounded, double-redacted tail of <c>crash.log</c> safely.</summary>
    public IReadOnlyList<string> ReadRedactedTailLines(int maxBytes = DefaultMaxTailBytes, int maxLines = 120)
    {
        if (maxBytes <= 0 || maxLines <= 0)
        {
            return [];
        }

        string rawTail;
        lock (_gate)
        {
            rawTail = ReadTailUtf8Unsafe(_logFilePath, maxBytes);
        }

        if (string.IsNullOrWhiteSpace(rawTail))
        {
            return [];
        }

        string[] split = rawTail.Split(["\r\n", "\n"], StringSplitOptions.RemoveEmptyEntries);
        int start = Math.Max(0, split.Length - maxLines);
        var result = new List<string>(split.Length - start);
        for (int i = start; i < split.Length; i++)
        {
            string redacted = DiagnosticRedactor.DoubleRedact(split[i]);
            if (!string.IsNullOrWhiteSpace(redacted))
            {
                result.Add(redacted);
            }
        }

        return result;
    }

    /// <summary>
    /// Extracts the most recent crash entry from <c>crash.log</c> into a bounded,
    /// double-redacted summary for Safe Mode recovery and diagnostic bundle export.
    /// </summary>
    public CrashBreadcrumbSummary? TryReadLastCrashBreadcrumb(int maxPreviewFrames = DefaultMaxPreviewFrames)
    {
        string rawTail;
        lock (_gate)
        {
            rawTail = ReadTailUtf8Unsafe(_logFilePath, Math.Max(MaxEntryBytes * 2, 8 * 1024));
        }

        if (string.IsNullOrWhiteSpace(rawTail))
        {
            return null;
        }

        string[] blocks = rawTail.Split(["\r\n\r\n", "\n\n"], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (blocks.Length == 0)
        {
            return null;
        }

        string latest = DiagnosticRedactor.DoubleRedact(blocks[^1]);
        string[] lines = latest.Split(["\r\n", "\n"], StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length == 0)
        {
            return null;
        }

        string header = lines[0];
        string timestamp = string.Empty;
        string sourceAndSummary = header;
        if (header.StartsWith('[') && header.IndexOf(']') is > 1 and int closeBracket)
        {
            timestamp = header[1..closeBracket].Trim();
            sourceAndSummary = header[(closeBracket + 1)..].Trim();
        }

        string source = "UnhandledException";
        string summary = sourceAndSummary;
        int colonIdx = sourceAndSummary.IndexOf(':');
        if (colonIdx > 0)
        {
            source = sourceAndSummary[..colonIdx].Trim();
            summary = sourceAndSummary[(colonIdx + 1)..].Trim();
        }

        source = DiagnosticRedactor.TruncateUtf8(DiagnosticRedactor.DoubleRedact(source), 128);
        summary = DiagnosticRedactor.TruncateUtf8(DiagnosticRedactor.DoubleRedact(summary), 512);

        int allowedFrames = Math.Clamp(maxPreviewFrames, 0, 16);
        var frames = new List<string>(Math.Min(allowedFrames, Math.Max(0, lines.Length - 1)));
        bool truncated = lines.Length - 1 > allowedFrames || latest.Contains("[truncated]", StringComparison.Ordinal);
        for (int i = 1; i < lines.Length && frames.Count < allowedFrames; i++)
        {
            string frame = DiagnosticRedactor.TruncateUtf8(DiagnosticRedactor.DoubleRedact(lines[i].Trim()), 256);
            if (frame.Length > 0)
            {
                frames.Add(frame);
            }
        }

        return new CrashBreadcrumbSummary(
            SchemaVersion: 1,
            Timestamp: timestamp,
            Source: source,
            Summary: summary,
            CallStackLines: frames,
            Truncated: truncated);
    }

    /// <summary>Deletes active and rotated crash logs best-effort without throwing.</summary>
    public bool TryClear()
    {
        lock (_gate)
        {
            bool cleared = true;
            try
            {
                if (File.Exists(_logFilePath))
                {
                    File.Delete(_logFilePath);
                }
            }
            catch
            {
                cleared = false;
            }

            try
            {
                if (File.Exists(_backupFilePath))
                {
                    File.Delete(_backupFilePath);
                }
            }
            catch
            {
                cleared = false;
            }

            return cleared;
        }
    }

    private bool TryWritePreformattedBody(string redactedBody)
    {
        string timestamp = _nowProvider().ToUniversalTime().ToString("O", CultureInfo.InvariantCulture);
        string prefix = $"[{timestamp}] ";
        const string terminator = "\n\n";
        int overheadBytes = Encoding.UTF8.GetByteCount(prefix) + Encoding.UTF8.GetByteCount(terminator);
        int bodyBudget = Math.Max(64, MaxEntryBytes - overheadBytes);
        string boundedBody = DiagnosticRedactor.TruncateUtf8(redactedBody.Replace("\r\n", "\n", StringComparison.Ordinal), bodyBudget);
        string fullEntry = prefix + boundedBody + terminator;
        byte[] entryBytes = Encoding.UTF8.GetBytes(fullEntry);

        if (entryBytes.Length > MaxEntryBytes)
        {
            // Final safeguard against unexpected encoding overhead.
            boundedBody = DiagnosticRedactor.TruncateUtf8(boundedBody, Math.Max(32, bodyBudget / 2));
            fullEntry = prefix + boundedBody + terminator;
            entryBytes = Encoding.UTF8.GetBytes(fullEntry);
        }

        lock (_gate)
        {
            try
            {
                string? directory = Path.GetDirectoryName(_logFilePath);
                if (!string.IsNullOrEmpty(directory))
                {
                    Directory.CreateDirectory(directory);
                }

                if (File.Exists(_logFilePath))
                {
                    long currentLength = new FileInfo(_logFilePath).Length;
                    if (currentLength + entryBytes.Length > MaxFileBytes)
                    {
                        File.Move(_logFilePath, _backupFilePath, overwrite: true);
                    }
                }

                using var fs = new FileStream(
                    _logFilePath,
                    FileMode.Append,
                    FileAccess.Write,
                    FileShare.Read);
                fs.Write(entryBytes, 0, entryBytes.Length);
                fs.Flush();
                return true;
            }
            catch
            {
                return false;
            }
        }
    }

    private static string ReadTailUtf8Unsafe(string path, int maxBytes)
    {
        try
        {
            if (!File.Exists(path))
            {
                return string.Empty;
            }

            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            long length = fs.Length;
            if (length <= 0)
            {
                return string.Empty;
            }

            int toRead = (int)Math.Min(length, maxBytes);
            long startPos = length - toRead;
            fs.Seek(startPos, SeekOrigin.Begin);
            byte[] buffer = new byte[toRead];
            int totalRead = 0;
            while (totalRead < toRead)
            {
                int read = fs.Read(buffer, totalRead, toRead - totalRead);
                if (read <= 0)
                {
                    break;
                }

                totalRead += read;
            }

            int utf8Offset = 0;
            if (startPos > 0)
            {
                // Skip leading UTF-8 continuation bytes so we never decode a split code point.
                while (utf8Offset < totalRead && (buffer[utf8Offset] & 0xC0) == 0x80)
                {
                    utf8Offset++;
                }
            }

            return Encoding.UTF8.GetString(buffer, utf8Offset, totalRead - utf8Offset);
        }
        catch
        {
            return string.Empty;
        }
    }
}
