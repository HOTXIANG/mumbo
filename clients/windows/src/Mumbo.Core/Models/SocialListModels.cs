using System.Text.Json;
using System.Text.Json.Serialization;
using Mumbo.Core.Serialization;

namespace Mumbo.Core.Models;

/// <summary>
/// Persistence abstraction for local-only social lists (friends, ignored users, aliases, and notes).
/// </summary>
public interface ISocialListStore
{
    SocialListPreferences Load();

    void Save(SocialListPreferences preferences);
}

/// <summary>
/// Per-user local social relationship and annotation metadata.
/// Stored strictly on-device and never transmitted to the server.
/// </summary>
public sealed record SocialEntry(
    [property: JsonPropertyName("user_id")] string UserId = "",
    [property: JsonPropertyName("is_friend")] bool IsFriend = false,
    [property: JsonPropertyName("is_ignored")] bool IsIgnored = false,
    [property: JsonPropertyName("ignore_voice_unmute_override")] bool IgnoreVoiceUnmuteOverride = false,
    [property: JsonPropertyName("alias")] string? Alias = null,
    [property: JsonPropertyName("note")] string? Note = null,
    [property: JsonPropertyName("last_known_display_name")] string? LastKnownDisplayName = null,
    [property: JsonPropertyName("updated_at_utc")] DateTimeOffset? UpdatedAtUtc = null)
{
    public const int MaxAliasLength = 64;
    public const int MaxNoteLength = 200;

    /// <summary>
    /// Returns <see langword="true"/> when this entry carries no friend flag, ignore flag,
    /// voice override, local alias, or private note and can be pruned from storage.
    /// </summary>
    [JsonIgnore]
    public bool IsDefault =>
        !IsFriend
        && !IsIgnored
        && !IgnoreVoiceUnmuteOverride
        && NormalizeAlias(Alias) is null
        && NormalizeNote(Note) is null;

    /// <summary>
    /// Returns <see langword="true"/> when ignoring this user applies default local voice mute.
    /// </summary>
    [JsonIgnore]
    public bool IsVoiceMutedByIgnore => IsIgnored && !IgnoreVoiceUnmuteOverride;

    /// <summary>Trims a user identity and returns <see langword="null"/> if blank.</summary>
    public static string? NormalizeUserId(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        string trimmed = raw.Trim();
        return trimmed.Length == 0 ? null : trimmed;
    }

    /// <summary>Trims a local alias, returns <see langword="null"/> if blank, and caps length at <see cref="MaxAliasLength"/>.</summary>
    public static string? NormalizeAlias(string? raw) => NormalizeCappedText(raw, MaxAliasLength);

    /// <summary>Trims a private note, returns <see langword="null"/> if blank, and caps length at <see cref="MaxNoteLength"/>.</summary>
    public static string? NormalizeNote(string? raw) => NormalizeCappedText(raw, MaxNoteLength);

    /// <summary>Trims an optional display name snapshot and returns <see langword="null"/> if blank.</summary>
    public static string? NormalizeDisplayName(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        string trimmed = raw.Trim();
        return trimmed.Length == 0 ? null : trimmed;
    }

    /// <summary>
    /// Returns a normalized copy enforcing length caps, mutual safety between friend and ignore
    /// (ignore wins if both are set), and clearing voice unmute override when not ignored.
    /// </summary>
    public static SocialEntry Normalize(string userId, SocialEntry entry)
    {
        ArgumentNullException.ThrowIfNull(entry);
        string normalizedId = NormalizeUserId(userId) ?? NormalizeUserId(entry.UserId) ?? string.Empty;
        bool isIgnored = entry.IsIgnored;
        bool isFriend = !isIgnored && entry.IsFriend;
        bool unmuteOverride = isIgnored && entry.IgnoreVoiceUnmuteOverride;

        return new SocialEntry(
            UserId: normalizedId,
            IsFriend: isFriend,
            IsIgnored: isIgnored,
            IgnoreVoiceUnmuteOverride: unmuteOverride,
            Alias: NormalizeAlias(entry.Alias),
            Note: NormalizeNote(entry.Note),
            LastKnownDisplayName: NormalizeDisplayName(entry.LastKnownDisplayName),
            UpdatedAtUtc: entry.UpdatedAtUtc);
    }

    /// <summary>
    /// Resolves the best available display label for this entry using
    /// alias -&gt; display name -&gt; last known display name -&gt; user ID precedence.
    /// </summary>
    public string ResolveLabel(string? serverDisplayName = null) =>
        NormalizeAlias(Alias)
        ?? NormalizeDisplayName(serverDisplayName)
        ?? NormalizeDisplayName(LastKnownDisplayName)
        ?? NormalizeUserId(UserId)
        ?? string.Empty;

    private static string? NormalizeCappedText(string? raw, int maxLength)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        string trimmed = raw.Trim();
        if (trimmed.Length == 0)
        {
            return null;
        }

        return trimmed.Length > maxLength ? trimmed[..maxLength] : trimmed;
    }
}

/// <summary>
/// Persisted collection of local-only social preferences (friends, ignored users, aliases, and notes).
/// </summary>
public sealed class SocialListPreferences
{
    public const int CurrentSchemaVersion = 1;

    private int _schemaVersion = CurrentSchemaVersion;
    private Dictionary<string, SocialEntry> _entries = new(StringComparer.Ordinal);

    [JsonPropertyName("schema_version")]
    public int SchemaVersion
    {
        get => _schemaVersion <= 0 ? CurrentSchemaVersion : _schemaVersion;
        set => _schemaVersion = value <= 0 ? CurrentSchemaVersion : value;
    }

    [JsonPropertyName("entries")]
    public Dictionary<string, SocialEntry> Entries
    {
        get => _entries;
        set => _entries = value is null
            ? new Dictionary<string, SocialEntry>(StringComparer.Ordinal)
            : new Dictionary<string, SocialEntry>(value, StringComparer.Ordinal);
    }

    [JsonIgnore]
    public int FriendCount => _entries.Values.Count(e => e.IsFriend && !e.IsIgnored);

    [JsonIgnore]
    public int IgnoredCount => _entries.Values.Count(e => e.IsIgnored);

    [JsonIgnore]
    public int AliasCount => _entries.Values.Count(e => SocialEntry.NormalizeAlias(e.Alias) is not null);

    [JsonIgnore]
    public int NoteCount => _entries.Values.Count(e => SocialEntry.NormalizeNote(e.Note) is not null);

    public static SocialListPreferences CreateEmpty() => new();

    public SocialListPreferences Clone()
    {
        var copy = new SocialListPreferences
        {
            SchemaVersion = SchemaVersion,
            Entries = new Dictionary<string, SocialEntry>(_entries, StringComparer.Ordinal),
        };
        return copy;
    }

    /// <summary>
    /// Normalizes keys and entry fields, enforces mutual safety and length caps,
    /// and removes blank/default entries.
    /// </summary>
    public void Prune()
    {
        var cleaned = new Dictionary<string, SocialEntry>(StringComparer.Ordinal);
        foreach ((string rawKey, SocialEntry? rawEntry) in _entries)
        {
            if (rawEntry is null)
            {
                continue;
            }

            string? key = SocialEntry.NormalizeUserId(rawKey) ?? SocialEntry.NormalizeUserId(rawEntry.UserId);
            if (key is null)
            {
                continue;
            }

            SocialEntry normalized = SocialEntry.Normalize(key, rawEntry);
            if (normalized.IsDefault)
            {
                continue;
            }

            if (cleaned.TryGetValue(key, out SocialEntry? existing))
            {
                cleaned[key] = PreferEntry(existing, normalized);
            }
            else
            {
                cleaned[key] = normalized;
            }
        }

        _entries = cleaned;
        _schemaVersion = CurrentSchemaVersion;
    }

    private static SocialEntry PreferEntry(SocialEntry existing, SocialEntry candidate)
    {
        if (existing.UpdatedAtUtc.HasValue && candidate.UpdatedAtUtc.HasValue)
        {
            return candidate.UpdatedAtUtc.Value > existing.UpdatedAtUtc.Value ? candidate : existing;
        }

        if (candidate.UpdatedAtUtc.HasValue && !existing.UpdatedAtUtc.HasValue)
        {
            return candidate;
        }

        // Preserve the earlier entry deterministically when timestamps tie or are absent.
        return existing;
    }

    public SocialEntry? GetEntry(string? userId)
    {
        string? key = SocialEntry.NormalizeUserId(userId);
        if (key is null)
        {
            return null;
        }

        return _entries.TryGetValue(key, out SocialEntry? entry) ? entry : null;
    }

    public bool IsFriend(string? userId)
    {
        SocialEntry? entry = GetEntry(userId);
        return entry is not null && entry.IsFriend && !entry.IsIgnored;
    }

    public bool IsIgnored(string? userId) => GetEntry(userId)?.IsIgnored == true;

    public string? GetAlias(string? userId) => SocialEntry.NormalizeAlias(GetEntry(userId)?.Alias);

    public string? GetNote(string? userId) => SocialEntry.NormalizeNote(GetEntry(userId)?.Note);

    /// <summary>
    /// Resolves a user's display name using precedence:
    /// local alias -&gt; <paramref name="displayName"/> -&gt; <paramref name="userId"/>.
    /// </summary>
    public string ResolveDisplayName(string? userId, string? displayName = null) =>
        ResolveDisplayName(this, userId, displayName);

    /// <summary>
    /// Pure display-name resolution helper using precedence:
    /// local alias -&gt; <paramref name="displayName"/> -&gt; <paramref name="userId"/>.
    /// </summary>
    public static string ResolveDisplayName(
        SocialListPreferences? preferences,
        string? userId,
        string? displayName = null)
    {
        string? normalizedId = SocialEntry.NormalizeUserId(userId);
        string? alias = normalizedId is not null ? preferences?.GetAlias(normalizedId) : null;
        if (alias is not null)
        {
            return alias;
        }

        string? normalizedDisplay = SocialEntry.NormalizeDisplayName(displayName);
        if (normalizedDisplay is not null)
        {
            return normalizedDisplay;
        }

        return normalizedId ?? string.Empty;
    }

    public IReadOnlyList<SocialEntry> GetFriends() =>
        _entries.Values
            .Where(e => e.IsFriend && !e.IsIgnored)
            .OrderBy(e => e.ResolveLabel(), StringComparer.OrdinalIgnoreCase)
            .ThenBy(e => e.UserId, StringComparer.Ordinal)
            .ToList();

    public IReadOnlyList<SocialEntry> GetIgnored() =>
        _entries.Values
            .Where(e => e.IsIgnored)
            .OrderBy(e => e.ResolveLabel(), StringComparer.OrdinalIgnoreCase)
            .ThenBy(e => e.UserId, StringComparer.Ordinal)
            .ToList();

    public IReadOnlyList<SocialEntry> GetAllActiveEntries() =>
        _entries.Values
            .Where(e => !e.IsDefault)
            .OrderByDescending(e => e.IsFriend)
            .ThenByDescending(e => e.IsIgnored)
            .ThenBy(e => e.ResolveLabel(), StringComparer.OrdinalIgnoreCase)
            .ThenBy(e => e.UserId, StringComparer.Ordinal)
            .ToList();

    /// <summary>
    /// Sets friend status for <paramref name="userId"/>. Setting <paramref name="isFriend"/> to
    /// <see langword="true"/> clears any active ignore flag and voice unmute override for mutual safety.
    /// </summary>
    public bool SetFriend(string? userId, bool isFriend, string? lastKnownDisplayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(userId);
        if (key is null)
        {
            return false;
        }

        SocialEntry current = _entries.TryGetValue(key, out SocialEntry? existing)
            ? existing
            : new SocialEntry(UserId: key);
        SocialEntry next = current with
        {
            UserId = key,
            IsFriend = isFriend,
            IsIgnored = isFriend ? false : current.IsIgnored,
            IgnoreVoiceUnmuteOverride = isFriend ? false : current.IgnoreVoiceUnmuteOverride,
            LastKnownDisplayName = SocialEntry.NormalizeDisplayName(lastKnownDisplayName) ?? current.LastKnownDisplayName,
            UpdatedAtUtc = DateTimeOffset.UtcNow,
        };

        return StoreEntry(key, next);
    }

    /// <summary>
    /// Sets ignore status for <paramref name="userId"/>. Setting <paramref name="isIgnored"/> to
    /// <see langword="true"/> clears any active friend flag and resets <see cref="SocialEntry.IgnoreVoiceUnmuteOverride"/>
    /// to <see langword="false"/> so local voice mute applies by default.
    /// </summary>
    public bool SetIgnored(string? userId, bool isIgnored, string? lastKnownDisplayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(userId);
        if (key is null)
        {
            return false;
        }

        SocialEntry current = _entries.TryGetValue(key, out SocialEntry? existing)
            ? existing
            : new SocialEntry(UserId: key);
        SocialEntry next = current with
        {
            UserId = key,
            IsIgnored = isIgnored,
            IsFriend = isIgnored ? false : current.IsFriend,
            IgnoreVoiceUnmuteOverride = false,
            LastKnownDisplayName = SocialEntry.NormalizeDisplayName(lastKnownDisplayName) ?? current.LastKnownDisplayName,
            UpdatedAtUtc = DateTimeOffset.UtcNow,
        };

        return StoreEntry(key, next);
    }

    /// <summary>
    /// Sets an independent manual voice unmute override while the user remains ignored.
    /// Ignored users must already have <see cref="SocialEntry.IsIgnored"/> set.
    /// </summary>
    public bool SetIgnoreVoiceUnmuteOverride(string? userId, bool unmuteOverride)
    {
        string? key = SocialEntry.NormalizeUserId(userId);
        if (key is null || !_entries.TryGetValue(key, out SocialEntry? existing) || !existing.IsIgnored)
        {
            return false;
        }

        if (existing.IgnoreVoiceUnmuteOverride == unmuteOverride)
        {
            return false;
        }

        SocialEntry next = existing with
        {
            IgnoreVoiceUnmuteOverride = unmuteOverride,
            UpdatedAtUtc = DateTimeOffset.UtcNow,
        };
        return StoreEntry(key, next);
    }

    /// <summary>
    /// Updates local alias and private note for <paramref name="userId"/>.
    /// Passing <see langword="null"/> or whitespace clears the corresponding field.
    /// </summary>
    public bool SetAliasAndNote(
        string? userId,
        string? alias,
        string? note,
        string? lastKnownDisplayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(userId);
        if (key is null)
        {
            return false;
        }

        SocialEntry current = _entries.TryGetValue(key, out SocialEntry? existing)
            ? existing
            : new SocialEntry(UserId: key);
        SocialEntry next = current with
        {
            UserId = key,
            Alias = SocialEntry.NormalizeAlias(alias),
            Note = SocialEntry.NormalizeNote(note),
            LastKnownDisplayName = SocialEntry.NormalizeDisplayName(lastKnownDisplayName) ?? current.LastKnownDisplayName,
            UpdatedAtUtc = DateTimeOffset.UtcNow,
        };

        return StoreEntry(key, next);
    }

    /// <summary>Removes any stored social metadata for <paramref name="userId"/>.</summary>
    public bool RemoveEntry(string? userId)
    {
        string? key = SocialEntry.NormalizeUserId(userId);
        return key is not null && _entries.Remove(key);
    }

    private bool StoreEntry(string key, SocialEntry rawEntry)
    {
        SocialEntry normalized = SocialEntry.Normalize(key, rawEntry);
        bool hadExisting = _entries.TryGetValue(key, out SocialEntry? existing);

        if (normalized.IsDefault)
        {
            return hadExisting && _entries.Remove(key);
        }

        bool unchanged = hadExisting
            && existing is not null
            && existing.IsFriend == normalized.IsFriend
            && existing.IsIgnored == normalized.IsIgnored
            && existing.IgnoreVoiceUnmuteOverride == normalized.IgnoreVoiceUnmuteOverride
            && string.Equals(existing.Alias, normalized.Alias, StringComparison.Ordinal)
            && string.Equals(existing.Note, normalized.Note, StringComparison.Ordinal)
            && string.Equals(existing.LastKnownDisplayName, normalized.LastKnownDisplayName, StringComparison.Ordinal);
        if (unchanged)
        {
            return false;
        }

        _entries[key] = normalized;
        return true;
    }
}

/// <summary>
/// Tolerant JSON serialization helper for <see cref="SocialListPreferences"/>.
/// Shared by Windows file persistence and unit tests.
/// </summary>
public static class SocialListSerializer
{
    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        TypeInfoResolver = MumboJsonContext.Default,
    };

    public static string Serialize(SocialListPreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        SocialListPreferences copy = preferences.Clone();
        copy.Prune();
        return JsonSerializer.Serialize(copy, JsonOptions.TypeInfo<SocialListPreferences>());
    }

    /// <summary>
    /// Deserializes JSON into a pruned, normalized <see cref="SocialListPreferences"/> instance.
    /// Returns an empty instance if the input is null, blank, or malformed.
    /// </summary>
    public static SocialListPreferences DeserializeOrDefault(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return SocialListPreferences.CreateEmpty();
        }

        try
        {
            using JsonDocument doc = JsonDocument.Parse(json);
            JsonElement root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return SocialListPreferences.CreateEmpty();
            }

            var parsed = new SocialListPreferences();
            if (TryGetPropertyAny(root, out JsonElement schemaEl, "schema_version", "schemaVersion")
                && schemaEl.ValueKind == JsonValueKind.Number
                && schemaEl.TryGetInt32(out int schemaVersion))
            {
                parsed.SchemaVersion = schemaVersion;
            }

            if (TryGetPropertyAny(root, out JsonElement entriesEl, "entries")
                && entriesEl.ValueKind == JsonValueKind.Object)
            {
                var entries = new Dictionary<string, SocialEntry>(StringComparer.Ordinal);
                foreach (JsonProperty prop in entriesEl.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.Object)
                    {
                        continue;
                    }

                    JsonElement obj = prop.Value;
                    string? rawUserId = GetString(obj, "user_id", "userId");
                    string? key = SocialEntry.NormalizeUserId(prop.Name) ?? SocialEntry.NormalizeUserId(rawUserId);
                    if (key is null)
                    {
                        continue;
                    }

                    var rawEntry = new SocialEntry(
                        UserId: rawUserId ?? key,
                        IsFriend: GetBool(obj, "is_friend", "isFriend"),
                        IsIgnored: GetBool(obj, "is_ignored", "isIgnored"),
                        IgnoreVoiceUnmuteOverride: GetBool(obj, "ignore_voice_unmute_override", "ignoreVoiceUnmuteOverride"),
                        Alias: GetString(obj, "alias"),
                        Note: GetString(obj, "note"),
                        LastKnownDisplayName: GetString(obj, "last_known_display_name", "lastKnownDisplayName"),
                        UpdatedAtUtc: GetDateTimeOffset(obj, "updated_at_utc", "updatedAtUtc"));

                    SocialEntry normalized = SocialEntry.Normalize(key, rawEntry);
                    if (normalized.IsDefault)
                    {
                        continue;
                    }

                    if (!entries.TryGetValue(key, out SocialEntry? existing)
                        || (normalized.UpdatedAtUtc.HasValue
                            && (!existing.UpdatedAtUtc.HasValue || normalized.UpdatedAtUtc.Value > existing.UpdatedAtUtc.Value)))
                    {
                        entries[key] = normalized;
                    }
                }

                parsed.Entries = entries;
            }

            parsed.Prune();
            return parsed;
        }
        catch (JsonException)
        {
            return SocialListPreferences.CreateEmpty();
        }
    }

    private static bool TryGetPropertyAny(JsonElement obj, out JsonElement value, params string[] names)
    {
        foreach (JsonProperty prop in obj.EnumerateObject())
        {
            foreach (string name in names)
            {
                if (string.Equals(prop.Name, name, StringComparison.OrdinalIgnoreCase))
                {
                    value = prop.Value;
                    return true;
                }
            }
        }

        value = default;
        return false;
    }

    private static bool GetBool(JsonElement obj, params string[] names) =>
        TryGetPropertyAny(obj, out JsonElement el, names)
        && el.ValueKind == JsonValueKind.True;

    private static string? GetString(JsonElement obj, params string[] names) =>
        TryGetPropertyAny(obj, out JsonElement el, names) && el.ValueKind == JsonValueKind.String
            ? el.GetString()
            : null;

    private static DateTimeOffset? GetDateTimeOffset(JsonElement obj, params string[] names) =>
        TryGetPropertyAny(obj, out JsonElement el, names)
        && el.ValueKind == JsonValueKind.String
        && el.TryGetDateTimeOffset(out DateTimeOffset dto)
            ? dto
            : null;
}
