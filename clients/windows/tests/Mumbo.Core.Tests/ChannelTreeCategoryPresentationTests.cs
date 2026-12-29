using System.Text.Json;
using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ChannelTreeCategoryPresentationTests
{
    private static Channel MakeChannel(
        string id = "ch-1",
        string? parentId = "root",
        string name = "General",
        bool hasPassword = false,
        EffectivePermissions? permissions = null) =>
        new(
            Id: id,
            ParentId: parentId,
            Name: name,
            Description: string.Empty,
            Position: 0,
            MaxUsers: 0,
            RoomName: $"mumbo-{id}",
            CreatedAt: "2026-12-27T00:00:00Z",
            MyPermissions: permissions,
            HasPassword: hasPassword);

    [Fact]
    public void Channel_DeserializesHasPasswordAndDefaultsSafely()
    {
        const string jsonWithPassword = """
            {
              "id": "studio-a",
              "parent_id": "root",
              "name": "Studio A",
              "description": "",
              "position": 0,
              "max_users": 0,
              "room_name": "mumbo-studio-a",
              "created_at": "2026-12-27T00:00:00Z",
              "has_password": true
            }
            """;
        Channel? withPassword = JsonSerializer.Deserialize<Channel>(jsonWithPassword);
        Assert.NotNull(withPassword);
        Assert.True(withPassword!.IsPasswordProtected);
        Assert.Equal(ChannelLockState.PasswordProtected, withPassword.LockState);
        Assert.True(withPassword.IsEnterable);

        const string jsonWithoutPassword = """
            {
              "id": "lobby",
              "parent_id": "root",
              "name": "Lobby",
              "description": "",
              "position": 0,
              "max_users": 0,
              "room_name": "mumbo-lobby",
              "created_at": "2026-12-27T00:00:00Z"
            }
            """;
        Channel? withoutPassword = JsonSerializer.Deserialize<Channel>(jsonWithoutPassword);
        Assert.NotNull(withoutPassword);
        Assert.False(withoutPassword!.IsPasswordProtected);
        Assert.Equal(ChannelLockState.Open, withoutPassword.LockState);
        Assert.True(withoutPassword.IsEnterable);
    }

    [Fact]
    public void Channel_Serialization_EmitsBooleanHasPasswordMatchingRustFfi()
    {
        string defaultJson = JsonSerializer.Serialize(MakeChannel());
        Assert.Contains("\"has_password\":false", defaultJson, StringComparison.Ordinal);
        Assert.DoesNotContain("\"has_password\":null", defaultJson, StringComparison.Ordinal);

        string trueJson = JsonSerializer.Serialize(MakeChannel(hasPassword: true));
        Assert.Contains("\"has_password\":true", trueJson, StringComparison.Ordinal);

        string falseJson = JsonSerializer.Serialize(MakeChannel(hasPassword: false));
        Assert.Contains("\"has_password\":false", falseJson, StringComparison.Ordinal);
    }

    [Fact]
    public void MissingPermissions_RemainEnterable()
    {
        Channel open = MakeChannel(hasPassword: false, permissions: null);
        Assert.Equal(ChannelLockState.Open, open.LockState);
        Assert.True(open.IsEnterable);
        Assert.Equal(ChannelPresentationKind.Channel, open.GetPresentationKind(hasChildren: false));
        Assert.Equal(ChannelPresentationKind.Channel, open.GetPresentationKind(hasChildren: true));

        Channel passworded = MakeChannel(hasPassword: true, permissions: null);
        Assert.Equal(ChannelLockState.PasswordProtected, passworded.LockState);
        Assert.True(passworded.IsEnterable);
        Assert.Equal(ChannelPresentationKind.PasswordChannel, passworded.GetPresentationKind(hasChildren: false));
        Assert.Equal(ChannelPresentationKind.PasswordChannel, passworded.GetPresentationKind(hasChildren: true));
    }

    [Fact]
    public void Restricted_TakesPrecedenceOverPasswordProtected()
    {
        var restrictedPerms = new EffectivePermissions(Traverse: true, Enter: false);
        Channel parent = MakeChannel(
            id: "events",
            name: "Events",
            hasPassword: true,
            permissions: restrictedPerms);
        Channel leaf = MakeChannel(
            id: "staff",
            name: "Staff Only",
            hasPassword: true,
            permissions: restrictedPerms);

        Assert.Equal(ChannelLockState.Restricted, parent.LockState);
        Assert.False(parent.IsEnterable);
        Assert.Equal(ChannelPresentationKind.CategoryFolder, parent.GetPresentationKind(hasChildren: true));

        Assert.Equal(ChannelLockState.Restricted, leaf.LockState);
        Assert.False(leaf.IsEnterable);
        Assert.Equal(ChannelPresentationKind.RestrictedChannel, leaf.GetPresentationKind(hasChildren: false));

        var childNode = new ChannelNode(MakeChannel(id: "town-hall", parentId: "events", name: "Town Hall"), []);
        var folderNode = new ChannelNode(parent, [childNode]);
        var leafNode = new ChannelNode(leaf, []);

        Assert.Equal(ChannelPresentationKind.CategoryFolder, folderNode.PresentationKind);
        Assert.False(folderNode.IsEnterable);
        Assert.Equal(ChannelPresentationKind.RestrictedChannel, leafNode.PresentationKind);
        Assert.False(leafNode.IsEnterable);
    }

    [Fact]
    public void EnterableParentChannel_RemainsStandardChannel()
    {
        var enterPerms = new EffectivePermissions(Traverse: true, Enter: true);
        Channel root = MakeChannel(id: "root", parentId: null, name: "Mumbo HQ", permissions: enterPerms);
        var childNode = new ChannelNode(MakeChannel(id: "lobby", parentId: "root", name: "Lobby"), []);
        var rootNode = new ChannelNode(root, [childNode]);

        Assert.Equal(ChannelPresentationKind.Channel, rootNode.PresentationKind);
        Assert.True(rootNode.IsEnterable);
    }

    [Fact]
    public void PresentationTokens_MatchAppleFourStateReference()
    {
        ChannelRowPresentation open = ChannelRowPresentation.Resolve(ChannelPresentationKind.Channel);
        Assert.True(open.UsesHashGlyph);
        Assert.Equal("#", open.LeadingGlyph);
        Assert.True(open.UsesRowSurfaceWhenUnselected);
        Assert.False(open.UsesSecondaryTitle);
        Assert.False(open.ShowsTrailingPasswordBadge);
        Assert.False(open.ShowsTrailingRestrictedBadge);
        Assert.True(open.ShowsJoinMenuAction);
        Assert.Equal(1.0, open.RestingRowOpacity);
        Assert.Equal(0.0, open.TopMargin);

        ChannelRowPresentation password = ChannelRowPresentation.Resolve(ChannelPresentationKind.PasswordChannel);
        Assert.True(password.UsesHashGlyph);
        Assert.True(password.UsesRowSurfaceWhenUnselected);
        Assert.True(password.ShowsTrailingPasswordBadge);
        Assert.False(password.ShowsTrailingRestrictedBadge);
        Assert.True(password.ShowsJoinMenuAction);

        ChannelRowPresentation folderExpanded = ChannelRowPresentation.Resolve(
            ChannelPresentationKind.CategoryFolder, isCollapsed: false);
        ChannelRowPresentation folderCollapsed = ChannelRowPresentation.Resolve(
            ChannelPresentationKind.CategoryFolder, isCollapsed: true);
        Assert.False(folderExpanded.UsesHashGlyph);
        Assert.Equal(ChannelRowPresentation.FolderExpandedGlyph, folderExpanded.LeadingGlyph);
        Assert.Equal(ChannelRowPresentation.FolderCollapsedGlyph, folderCollapsed.LeadingGlyph);
        Assert.False(folderExpanded.UsesRowSurfaceWhenUnselected);
        Assert.True(folderExpanded.UsesSemiBoldTitle);
        Assert.True(folderExpanded.UsesSecondaryTitle);
        Assert.False(folderExpanded.ShowsTrailingPasswordBadge);
        Assert.False(folderExpanded.ShowsTrailingRestrictedBadge);
        Assert.False(folderExpanded.ShowsJoinMenuAction);
        Assert.Equal(1.0, folderExpanded.RestingRowOpacity);
        Assert.Equal(2.0, folderExpanded.TopMargin);
        Assert.Equal(13.0, folderExpanded.TitleFontSize);
        Assert.Equal("Category folder", folderExpanded.LeadingIconAccessibilityLabel);

        ChannelRowPresentation restricted = ChannelRowPresentation.Resolve(
            ChannelPresentationKind.RestrictedChannel);
        Assert.False(restricted.UsesHashGlyph);
        Assert.Equal(ChannelRowPresentation.RestrictedLeafGlyph, restricted.LeadingGlyph);
        Assert.False(restricted.UsesRowSurfaceWhenUnselected);
        Assert.True(restricted.UsesRegularTitle);
        Assert.True(restricted.UsesSecondaryTitle);
        Assert.False(restricted.ShowsTrailingPasswordBadge);
        Assert.False(restricted.ShowsTrailingRestrictedBadge);
        Assert.False(restricted.ShowsJoinMenuAction);
        Assert.Equal(0.78, restricted.RestingRowOpacity);
        Assert.Equal(0.55, restricted.GetEffectiveOpacity(isHidden: true));
        Assert.Equal("Restricted channel", restricted.LeadingIconAccessibilityLabel);
        Assert.Equal("Restricted: enter permission denied", restricted.LeadingIconToolTip);
    }

    [Fact]
    public void PresentationKindExtensions_MatchContract()
    {
        Assert.True(ChannelPresentationKind.Channel.IsEnterable());
        Assert.True(ChannelPresentationKind.PasswordChannel.IsEnterable());
        Assert.False(ChannelPresentationKind.CategoryFolder.IsEnterable());
        Assert.False(ChannelPresentationKind.RestrictedChannel.IsEnterable());

        Assert.True(ChannelPresentationKind.Channel.ShowsJoinAction());
        Assert.True(ChannelPresentationKind.PasswordChannel.ShowsJoinAction());
        Assert.False(ChannelPresentationKind.CategoryFolder.ShowsJoinAction());
        Assert.False(ChannelPresentationKind.RestrictedChannel.ShowsJoinAction());

        Assert.True(ChannelPresentationKind.CategoryFolder.IsCategoryFolder());
        Assert.False(ChannelPresentationKind.Channel.IsCategoryFolder());
        Assert.False(ChannelPresentationKind.PasswordChannel.IsCategoryFolder());
        Assert.False(ChannelPresentationKind.RestrictedChannel.IsCategoryFolder());
    }

    [Fact]
    public void ResolveTap_GatesJoinForCategoryFolderAndRestrictedLeaf()
    {
        // Category folder: both single and rapid double click toggle collapse and never join.
        ChannelRowTapDecision folderTap1 = ChannelRowPresentation.ResolveTap(
            ChannelPresentationKind.CategoryFolder, "events", null, 0, 1000, 400);
        Assert.Equal(ChannelRowTapAction.ToggleCollapse, folderTap1.Action);
        Assert.Null(folderTap1.NextLastTapChannelId);

        ChannelRowTapDecision folderTap2 = ChannelRowPresentation.ResolveTap(
            ChannelPresentationKind.CategoryFolder, "events", "events", 1000, 1100, 400);
        Assert.Equal(ChannelRowTapAction.ToggleCollapse, folderTap2.Action);
        Assert.Null(folderTap2.NextLastTapChannelId);

        // Restricted leaf: both single and rapid double click only select and never join.
        ChannelRowTapDecision leafTap1 = ChannelRowPresentation.ResolveTap(
            ChannelPresentationKind.RestrictedChannel, "staff", null, 0, 2000, 400);
        Assert.Equal(ChannelRowTapAction.Select, leafTap1.Action);
        Assert.Null(leafTap1.NextLastTapChannelId);

        ChannelRowTapDecision leafTap2 = ChannelRowPresentation.ResolveTap(
            ChannelPresentationKind.RestrictedChannel, "staff", "staff", 2000, 2100, 400);
        Assert.Equal(ChannelRowTapAction.Select, leafTap2.Action);
        Assert.Null(leafTap2.NextLastTapChannelId);

        // Enterable channels: double click joins and consumes the pair.
        foreach (ChannelPresentationKind enterable in new[]
                 {
                     ChannelPresentationKind.Channel,
                     ChannelPresentationKind.PasswordChannel,
                 })
        {
            ChannelRowTapDecision first = ChannelRowPresentation.ResolveTap(
                enterable, "lobby", null, 0, 3000, 400);
            Assert.Equal(ChannelRowTapAction.Select, first.Action);
            Assert.Equal("lobby", first.NextLastTapChannelId);

            ChannelRowTapDecision second = ChannelRowPresentation.ResolveTap(
                enterable, "lobby", first.NextLastTapChannelId, first.NextLastTapTimestampMs, 3250, 400);
            Assert.Equal(ChannelRowTapAction.SelectAndJoin, second.Action);
            Assert.Null(second.NextLastTapChannelId);

            ChannelRowTapDecision third = ChannelRowPresentation.ResolveTap(
                enterable, "lobby", second.NextLastTapChannelId, second.NextLastTapTimestampMs, 3300, 400);
            Assert.Equal(ChannelRowTapAction.Select, third.Action);
        }
    }

    [Theory]
    [InlineData(ChannelPresentationKind.Channel, ChannelRowTapAction.SelectAndJoin)]
    [InlineData(ChannelPresentationKind.PasswordChannel, ChannelRowTapAction.SelectAndJoin)]
    [InlineData(ChannelPresentationKind.CategoryFolder, ChannelRowTapAction.ToggleCollapse)]
    [InlineData(ChannelPresentationKind.RestrictedChannel, ChannelRowTapAction.Select)]
    public void ResolveTap_SystemDoubleTap_JoinsOnlyEnterableChannels(
        ChannelPresentationKind kind,
        ChannelRowTapAction expected)
    {
        // The double-click time in Windows can be longer than the 600 ms that the tracker accepts.
        ChannelRowTapDecision second = ChannelRowPresentation.ResolveTap(
            kind, "lobby", "lobby", 1000, 1850, 900, isSystemDoubleTap: true);
        Assert.Equal(expected, second.Action);

        // The pair is consumed, so a third click selects and does not join again.
        ChannelRowTapDecision third = ChannelRowPresentation.ResolveTap(
            kind, "lobby", second.NextLastTapChannelId, second.NextLastTapTimestampMs, 1950, 900);
        Assert.NotEqual(ChannelRowTapAction.SelectAndJoin, third.Action);
    }

    [Fact]
    public void ToolTipAndAccessibilityText_MatchPresentationKind()
    {
        ChannelRowPresentation folder = ChannelRowPresentation.Resolve(ChannelPresentationKind.CategoryFolder);
        Assert.Contains("Category folder — click to expand", folder.FormatRowToolTip("Events", null, isCollapsed: true));
        Assert.Contains("Category folder — click to collapse", folder.FormatRowToolTip("Events", "All events", isCollapsed: false));
        Assert.Equal("Category folder Events", folder.FormatRowAccessibilityName("Events"));

        ChannelRowPresentation restricted = ChannelRowPresentation.Resolve(ChannelPresentationKind.RestrictedChannel);
        Assert.Contains("Restricted: enter permission denied", restricted.FormatRowToolTip("Staff Only", null, isCollapsed: false));
        Assert.Equal("Restricted channel Staff Only", restricted.FormatRowAccessibilityName("Staff Only"));

        ChannelRowPresentation channel = ChannelRowPresentation.Resolve(ChannelPresentationKind.Channel);
        Assert.Contains("Double-click or press Enter to join", channel.FormatRowToolTip("Lobby", null, isCollapsed: false));
        Assert.Equal("Channel Lobby", channel.FormatRowAccessibilityName("Lobby"));
    }
}
