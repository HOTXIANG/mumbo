using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class SocialListsTests
{
    private sealed class InMemorySocialListStore : ISocialListStore
    {
        public SocialListPreferences Data { get; set; } = SocialListPreferences.CreateEmpty();
        public int LoadCalls { get; private set; }
        public int SaveCalls { get; private set; }

        public SocialListPreferences Load()
        {
            LoadCalls++;
            return Data.Clone();
        }

        public void Save(SocialListPreferences preferences)
        {
            SaveCalls++;
            Data = preferences.Clone();
        }
    }

    private sealed class ThrowingSocialListStore : ISocialListStore
    {
        public SocialListPreferences Load() => throw new IOException("corrupt file");

        public void Save(SocialListPreferences preferences) => throw new IOException("disk full");
    }

    private sealed class StubBookmarkStore(params ServerBookmark[] bookmarks) : IBookmarkStore
    {
        private List<ServerBookmark> _bookmarks = [.. bookmarks];

        public IReadOnlyList<ServerBookmark> Load() => _bookmarks.AsReadOnly();

        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => _bookmarks = [.. bookmarks];
    }

    [Fact]
    public void SocialEntry_Normalization_TrimsCapsAndDetectsDefault()
    {
        Assert.Null(SocialEntry.NormalizeUserId("   "));
        Assert.Equal("user-1", SocialEntry.NormalizeUserId("  user-1  "));
        Assert.Null(SocialEntry.NormalizeAlias(" \t\n "));
        Assert.Null(SocialEntry.NormalizeNote("   "));

        string longAlias = new('a', SocialEntry.MaxAliasLength + 25);
        string longNote = new('n', SocialEntry.MaxNoteLength + 50);

        Assert.Equal(SocialEntry.MaxAliasLength, SocialEntry.NormalizeAlias(longAlias)!.Length);
        Assert.Equal(SocialEntry.MaxNoteLength, SocialEntry.NormalizeNote(longNote)!.Length);

        var blank = new SocialEntry(UserId: "u1", Alias: "   ", Note: "\n");
        Assert.True(blank.IsDefault);

        var normalized = SocialEntry.Normalize(" u1 ", new SocialEntry(
            UserId: "wrong",
            IsFriend: true,
            IsIgnored: true,
            IgnoreVoiceUnmuteOverride: true,
            Alias: "  " + longAlias,
            Note: "  " + longNote));

        Assert.Equal("u1", normalized.UserId);
        Assert.True(normalized.IsIgnored);
        Assert.False(normalized.IsFriend);
        Assert.True(normalized.IgnoreVoiceUnmuteOverride);
        Assert.Equal(SocialEntry.MaxAliasLength, normalized.Alias!.Length);
        Assert.Equal(SocialEntry.MaxNoteLength, normalized.Note!.Length);
    }

    [Fact]
    public void ResolveDisplayName_FollowsAliasThenDisplayNameThenIdentity()
    {
        var prefs = SocialListPreferences.CreateEmpty();
        prefs.SetAliasAndNote("alice-id", "Captain Alice", "Raid lead", "Alice");

        Assert.Equal("Captain Alice", prefs.ResolveDisplayName("alice-id", "Alice Server"));
        Assert.Equal("Alice Server", prefs.ResolveDisplayName("bob-id", "Alice Server"));
        Assert.Equal("bob-id", prefs.ResolveDisplayName("bob-id", "   "));
        Assert.Equal("bob-id", prefs.ResolveDisplayName("  bob-id  ", null));
        Assert.Equal(string.Empty, prefs.ResolveDisplayName("   ", "   "));

        Assert.Equal("Fallback", SocialListPreferences.ResolveDisplayName(null, "u1", "Fallback"));
        Assert.Equal("u1", SocialListPreferences.ResolveDisplayName(null, "u1", null));
    }

    [Fact]
    public void FriendAndIgnore_MutualSafetyAndVoiceOverride()
    {
        var prefs = SocialListPreferences.CreateEmpty();

        Assert.True(prefs.SetFriend("u1", true, "Alice"));
        Assert.True(prefs.IsFriend("u1"));
        Assert.False(prefs.IsIgnored("u1"));
        Assert.Equal(1, prefs.FriendCount);
        Assert.Equal(0, prefs.IgnoredCount);

        // Ignoring clears Friend and resets override to false (default voice mute).
        Assert.True(prefs.SetIgnored("u1", true, "Alice"));
        Assert.False(prefs.IsFriend("u1"));
        Assert.True(prefs.IsIgnored("u1"));
        Assert.False(prefs.GetEntry("u1")!.IgnoreVoiceUnmuteOverride);
        Assert.True(prefs.GetEntry("u1")!.IsVoiceMutedByIgnore);
        Assert.Equal(0, prefs.FriendCount);
        Assert.Equal(1, prefs.IgnoredCount);

        // Manual unmute override keeps chat ignored but stops default voice mute.
        Assert.True(prefs.SetIgnoreVoiceUnmuteOverride("u1", true));
        Assert.True(prefs.IsIgnored("u1"));
        Assert.False(prefs.GetEntry("u1")!.IsVoiceMutedByIgnore);

        // Re-friending clears Ignore and voice unmute override.
        Assert.True(prefs.SetFriend("u1", true));
        Assert.True(prefs.IsFriend("u1"));
        Assert.False(prefs.IsIgnored("u1"));
        Assert.False(prefs.GetEntry("u1")!.IgnoreVoiceUnmuteOverride);

        // Clearing Friend removes default entry completely.
        Assert.True(prefs.SetFriend("u1", false));
        Assert.Null(prefs.GetEntry("u1"));
        Assert.Empty(prefs.Entries);

        // Voice override is rejected for non-ignored users.
        Assert.False(prefs.SetIgnoreVoiceUnmuteOverride("u1", true));
    }

    [Fact]
    public void AliasAndNote_CountsAndPruning()
    {
        var prefs = SocialListPreferences.CreateEmpty();

        Assert.True(prefs.SetAliasAndNote("u1", "Ace", "Best sniper", "Alice"));
        Assert.True(prefs.SetAliasAndNote("u2", null, "Note only", "Bob"));

        Assert.Equal(1, prefs.AliasCount);
        Assert.Equal(2, prefs.NoteCount);
        Assert.Equal("Ace", prefs.GetAlias("u1"));
        Assert.Equal("Best sniper", prefs.GetNote("u1"));
        Assert.Null(prefs.GetAlias("u2"));
        Assert.Equal("Note only", prefs.GetNote("u2"));

        // Clearing both alias and note prunes entry.
        Assert.True(prefs.SetAliasAndNote("u2", "  ", ""));
        Assert.Null(prefs.GetEntry("u2"));
        Assert.Equal(1, prefs.NoteCount);

        // No-op update returns false.
        Assert.False(prefs.SetAliasAndNote("u1", "Ace", "Best sniper", "Alice"));
    }

    [Fact]
    public void SocialListSerializer_RoundTripsAndHandlesBackwardCompatAndMalformedJson()
    {
        var original = SocialListPreferences.CreateEmpty();
        original.SetFriend("friend-1", true, "Dana");
        original.SetIgnored("ignored-1", true, "Spammer");
        original.SetIgnoreVoiceUnmuteOverride("ignored-1", true);
        original.SetAliasAndNote("friend-1", "D", "Teammate", "Dana");

        string json = SocialListSerializer.Serialize(original);
        SocialListPreferences restored = SocialListSerializer.DeserializeOrDefault(json);

        Assert.Equal(SocialListPreferences.CurrentSchemaVersion, restored.SchemaVersion);
        Assert.True(restored.IsFriend("friend-1"));
        Assert.Equal("D", restored.GetAlias("friend-1"));
        Assert.Equal("Teammate", restored.GetNote("friend-1"));
        Assert.True(restored.IsIgnored("ignored-1"));
        Assert.True(restored.GetEntry("ignored-1")!.IgnoreVoiceUnmuteOverride);

        // Backward-compat: missing schema_version, mixed casing, unknown fields, and conflicting flags.
        const string legacyJson = """
            {
              "unknown_future_field": 123,
              "entries": {
                " u-legacy ": {
                  "userId": "ignored-dup",
                  "isFriend": true,
                  "isIgnored": true,
                  "alias": "  Legacy  ",
                  "note": "  hi  "
                },
                "empty-user": {
                  "is_friend": false,
                  "is_ignored": false
                }
              }
            }
            """;

        SocialListPreferences legacy = SocialListSerializer.DeserializeOrDefault(legacyJson);
        Assert.Equal(SocialListPreferences.CurrentSchemaVersion, legacy.SchemaVersion);
        Assert.Single(legacy.Entries);
        Assert.True(legacy.IsIgnored("u-legacy"));
        Assert.False(legacy.IsFriend("u-legacy"));
        Assert.Equal("Legacy", legacy.GetAlias("u-legacy"));
        Assert.Equal("hi", legacy.GetNote("u-legacy"));

        // Malformed / blank / null inputs fall back safely to empty preferences.
        Assert.Empty(SocialListSerializer.DeserializeOrDefault(null).Entries);
        Assert.Empty(SocialListSerializer.DeserializeOrDefault("   ").Entries);
        Assert.Empty(SocialListSerializer.DeserializeOrDefault("{ not valid json").Entries);
        Assert.Empty(SocialListSerializer.DeserializeOrDefault("null").Entries);
        Assert.Empty(SocialListSerializer.DeserializeOrDefault("[]").Entries);

        // Whitespace-trimmed duplicate keys preserve the first / newer entry deterministically.
        const string dupJson = """
            {
              "entries": {
                "dup-user": {
                  "is_friend": true,
                  "alias": "First",
                  "updated_at_utc": "2026-01-02T00:00:00Z"
                },
                " dup-user ": {
                  "is_friend": true,
                  "alias": "Older",
                  "updated_at_utc": "2026-01-01T00:00:00Z"
                }
              }
            }
            """;
        SocialListPreferences deduped = SocialListSerializer.DeserializeOrDefault(dupJson);
        Assert.Single(deduped.Entries);
        Assert.Equal("First", deduped.GetAlias("dup-user"));
    }

    [Fact]
    public void MumboSessionStore_SocialListsIntegration_PersistsAndNotifies()
    {
        var initial = SocialListPreferences.CreateEmpty();
        initial.SetFriend("seed-friend", true, "Seed");
        var store = new InMemorySocialListStore { Data = initial };
        var bookmark = new ServerBookmark("b1", "Test", "https://example.test", "self-id", "Self");

        using var session = new MumboSessionStore(
            transport: new MockVoiceTransport(),
            bookmarkStore: new StubBookmarkStore(bookmark),
            socialListStore: store);

        Assert.Equal(1, store.LoadCalls);
        Assert.Same(store, session.SocialListStore);
        Assert.True(session.IsFriend("seed-friend"));

        var changedProps = new List<string>();
        session.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is not null)
            {
                changedProps.Add(e.PropertyName);
            }
        };

        // ToggleFriend adds friend, persists, and raises SocialLists + ParticipantsByChannel.
        Assert.True(session.ToggleFriend("peer-1", "Peer One"));
        Assert.True(session.IsFriend("peer-1"));
        Assert.Equal(1, store.SaveCalls);
        Assert.Contains(nameof(MumboSessionStore.SocialLists), changedProps);
        Assert.Contains(nameof(MumboSessionStore.ParticipantsByChannel), changedProps);

        // ToggleIgnored switches peer-1 from friend to ignored.
        changedProps.Clear();
        Assert.True(session.ToggleIgnored("peer-1", "Peer One"));
        Assert.False(session.IsFriend("peer-1"));
        Assert.True(session.IsIgnored("peer-1"));
        Assert.Equal(2, store.SaveCalls);
        Assert.Contains(nameof(MumboSessionStore.SocialLists), changedProps);
        Assert.Contains(nameof(MumboSessionStore.ParticipantsByChannel), changedProps);

        // Alias & note resolution.
        changedProps.Clear();
        session.SetLocalAliasAndNote("peer-1", "Buddy", "Old teammate", "Peer One");
        Assert.Equal("Buddy", session.GetLocalAlias("peer-1"));
        Assert.Equal("Old teammate", session.GetLocalNote("peer-1"));
        Assert.Equal("Buddy", session.ResolveSocialDisplayName("peer-1", "Peer One"));
        Assert.Equal("Other", session.ResolveSocialDisplayName("peer-2", "Other"));
        Assert.Equal(3, store.SaveCalls);
        Assert.True(store.Data.IsIgnored("peer-1"));
        Assert.Equal("Buddy", store.Data.GetAlias("peer-1"));

        // Default constructor compatibility & throwing store fallback.
        using var defaultSession = new MumboSessionStore(new MockVoiceTransport());
        Assert.Null(defaultSession.SocialListStore);
        Assert.Empty(defaultSession.SocialLists.Entries);

        using var resilientSession = new MumboSessionStore(
            transport: new MockVoiceTransport(),
            socialListStore: new ThrowingSocialListStore());
        resilientSession.ToggleFriend("peer-9", "Peer Nine");
        Assert.True(resilientSession.IsFriend("peer-9"));
    }
}
