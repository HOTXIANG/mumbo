using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;

[assembly: InternalsVisibleTo("Mumbo.Core.Tests")]

namespace Mumbo.Core.Services;

/// <summary>
/// Persistence abstraction for saved server bookmarks.
/// </summary>
public interface IBookmarkStore
{
    IReadOnlyList<ServerBookmark> Load();

    void Save(IReadOnlyList<ServerBookmark> bookmarks);
}

/// <summary>
/// Stateful session coordinator shared by WinUI 3 views and unit tests.
/// Uses <see cref="MumboCoreNative"/> for deterministic channel tree building/flattening
/// and <see cref="IVoiceTransport"/> for decoupled voice session control.
/// </summary>
public sealed class MumboSessionStore : INotifyPropertyChanged, IDisposable
{
    private readonly IVoiceTransport _transport;
    private readonly IBookmarkStore? _bookmarkStore;
    private readonly Func<string, MumboApiClient> _clientFactory;
    private readonly List<ServerBookmark> _bookmarks = [];

    private MumboApiClient? _apiClient;
    private ServerBookmark? _activeBookmark;
    private ServerInfo? _serverInfo;
    private IReadOnlyList<Channel> _channels = [];
    private IReadOnlyList<ChannelNode> _channelTree = [];
    private IReadOnlyList<FlatChannelEntry> _flatChannels = [];
    private string _searchQuery = string.Empty;
    private string? _selectedChannelId;
    private long? _latencyMs;
    private bool _isConnected;
    private bool _isBusy;
    private TransmitMode _transmitMode = TransmitMode.VoiceActivity;
    private ToastMessage? _latestToast;

    public MumboSessionStore(
        IVoiceTransport transport,
        IBookmarkStore? bookmarkStore = null,
        Func<string, MumboApiClient>? clientFactory = null)
    {
        _transport = transport ?? throw new ArgumentNullException(nameof(transport));
        _bookmarkStore = bookmarkStore;
        _clientFactory = clientFactory ?? (url => new MumboApiClient(url));

        _transport.StateChanged += OnTransportStateChanged;

        IReadOnlyList<ServerBookmark>? loaded = _bookmarkStore?.Load();
        if (loaded is { Count: > 0 })
        {
            _bookmarks.AddRange(loaded);
        }
        else
        {
            _bookmarks.Add(ServerBookmark.CreateDefault());
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public IReadOnlyList<ServerBookmark> Bookmarks => _bookmarks.AsReadOnly();

    public ServerBookmark? ActiveBookmark
    {
        get => _activeBookmark;
        private set => SetProperty(ref _activeBookmark, value);
    }

    public ServerInfo? ServerInfo
    {
        get => _serverInfo;
        private set => SetProperty(ref _serverInfo, value);
    }

    public IReadOnlyList<Channel> Channels
    {
        get => _channels;
        private set => SetProperty(ref _channels, value);
    }

    public IReadOnlyList<ChannelNode> ChannelTree
    {
        get => _channelTree;
        private set => SetProperty(ref _channelTree, value);
    }

    public IReadOnlyList<FlatChannelEntry> FlatChannels
    {
        get => _flatChannels;
        private set => SetProperty(ref _flatChannels, value);
    }

    public string SearchQuery
    {
        get => _searchQuery;
        set
        {
            if (SetProperty(ref _searchQuery, value))
            {
                RebuildFilteredTree();
            }
        }
    }

    public string? SelectedChannelId
    {
        get => _selectedChannelId;
        set => SetProperty(ref _selectedChannelId, value);
    }

    public long? LatencyMs
    {
        get => _latencyMs;
        private set => SetProperty(ref _latencyMs, value);
    }

    public bool IsConnected
    {
        get => _isConnected;
        private set => SetProperty(ref _isConnected, value);
    }

    public bool IsBusy
    {
        get => _isBusy;
        private set => SetProperty(ref _isBusy, value);
    }

    public TransmitMode TransmitMode
    {
        get => _transmitMode;
        set
        {
            if (SetProperty(ref _transmitMode, value))
            {
                _ = SyncTransmitModeSafeAsync(value);
            }
        }
    }

    public ToastMessage? LatestToast
    {
        get => _latestToast;
        private set => SetProperty(ref _latestToast, value);
    }

    public VoiceConnectionState VoiceState => _transport.ConnectionState;

    public string? ActiveChannelId => _transport.ActiveChannelId;

    public bool IsMuted => _transport.IsMuted;

    public bool IsDeafened => _transport.IsDeafened;

    public bool IsTransmitting => _transport.IsTransmitting;

    public IReadOnlyList<ParticipantState> Participants => _transport.Participants;

    public void AddOrUpdateBookmark(ServerBookmark bookmark)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        int index = _bookmarks.FindIndex(b => b.Id == bookmark.Id);
        if (index >= 0)
        {
            _bookmarks[index] = bookmark;
        }
        else
        {
            _bookmarks.Add(bookmark);
        }

        _bookmarkStore?.Save(_bookmarks);
        OnPropertyChanged(nameof(Bookmarks));
    }

    public void RemoveBookmark(string bookmarkId)
    {
        int removed = _bookmarks.RemoveAll(b => b.Id == bookmarkId);
        if (removed > 0)
        {
            _bookmarkStore?.Save(_bookmarks);
            OnPropertyChanged(nameof(Bookmarks));
        }
    }

    public async Task ConnectAsync(ServerBookmark bookmark, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        IsBusy = true;
        try
        {
            MumboApiClient client = _clientFactory(bookmark.BaseUrl);
            var stopwatch = Stopwatch.StartNew();
            _ = await client.GetHealthAsync(cancellationToken).ConfigureAwait(false);
            stopwatch.Stop();

            ServerInfo info = await client.GetServerInfoAsync(cancellationToken).ConfigureAwait(false);
            IReadOnlyList<Channel> channels = await client.ListChannelsAsync(cancellationToken).ConfigureAwait(false);

            _apiClient = client;
            ActiveBookmark = bookmark;
            ServerInfo = info;
            LatencyMs = stopwatch.ElapsedMilliseconds;
            IsConnected = true;

            ApplyChannels(channels);
            SelectedChannelId ??= info.RootChannelId;
            PushToast("Connected", $"Connected to {info.Name} ({LatencyMs} ms).", ToastSeverity.Success);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            IsConnected = false;
            PushToast("Connection failed", ex.Message, ToastSeverity.Error);
            throw;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public async Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
        _apiClient = null;
        ActiveBookmark = null;
        ServerInfo = null;
        LatencyMs = null;
        IsConnected = false;
        SelectedChannelId = null;
        ApplyChannels([]);
        PushToast("Disconnected", "Disconnected from server.", ToastSeverity.Info);
    }

    public async Task RefreshChannelsAsync(CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        IsBusy = true;
        try
        {
            IReadOnlyList<Channel> channels = await client.ListChannelsAsync(cancellationToken).ConfigureAwait(false);
            ApplyChannels(channels);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            PushToast("Refresh failed", ex.Message, ToastSeverity.Error);
            throw;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public async Task<Channel> CreateChannelAsync(
        CreateChannelRequest request,
        CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        IsBusy = true;
        try
        {
            Channel created = await client.CreateChannelAsync(request, cancellationToken).ConfigureAwait(false);
            await RefreshChannelsAsync(cancellationToken).ConfigureAwait(false);
            SelectedChannelId = created.Id;
            PushToast("Channel created", $"Created \"{created.Name}\".", ToastSeverity.Success);
            return created;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            PushToast("Create failed", ex.Message, ToastSeverity.Error);
            throw;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public async Task DeleteChannelAsync(string channelId, CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        IsBusy = true;
        try
        {
            await client.DeleteChannelAsync(channelId, cancellationToken).ConfigureAwait(false);
            if (ActiveChannelId == channelId)
            {
                await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
            }

            await RefreshChannelsAsync(cancellationToken).ConfigureAwait(false);
            PushToast("Channel deleted", $"Deleted channel {channelId}.", ToastSeverity.Info);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            PushToast("Delete failed", ex.Message, ToastSeverity.Error);
            throw;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public async Task JoinChannelAsync(string channelId, CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        ServerBookmark bookmark = ActiveBookmark
            ?? throw new InvalidOperationException("No active server bookmark.");

        if (_transport.ConnectionState == VoiceConnectionState.Connected
            && string.Equals(_transport.ActiveChannelId, channelId, StringComparison.Ordinal))
        {
            SelectedChannelId = channelId;
            return;
        }

        IsBusy = true;
        try
        {
            var tokenRequest = new JoinTokenRequest(
                Identity: bookmark.Identity,
                DisplayName: string.IsNullOrWhiteSpace(bookmark.DisplayName)
                    ? bookmark.Identity
                    : bookmark.DisplayName);

            JoinTokenResponse token = await client.RequestJoinTokenAsync(channelId, tokenRequest, cancellationToken)
                .ConfigureAwait(false);
            if (_transport.ConnectionState != VoiceConnectionState.Disconnected)
            {
                await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
            }

            await _transport.ConnectAsync(token, cancellationToken).ConfigureAwait(false);
            SelectedChannelId = channelId;
            if (_transmitMode == TransmitMode.VoiceActivity && !_transport.IsMuted && !_transport.IsDeafened)
            {
                if (await TrySetTransmittingAsync(
                        true,
                        cancellationToken,
                        context: $"Joined {token.RoomName}.").ConfigureAwait(false))
                {
                    PushToast("Joined channel", $"Joined {token.RoomName}.", ToastSeverity.Success);
                }
            }
            else
            {
                if (_transport.IsTransmitting)
                {
                    await TrySetTransmittingAsync(false, cancellationToken).ConfigureAwait(false);
                }

                PushToast("Joined channel", $"Joined {token.RoomName}.", ToastSeverity.Success);
            }
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            PushToast("Join failed", ex.Message, ToastSeverity.Error);
            throw;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public Task LeaveChannelAsync(CancellationToken cancellationToken = default) =>
        _transport.DisconnectAsync(cancellationToken);

    public async Task SetTransmitModeAsync(TransmitMode mode, CancellationToken cancellationToken = default)
    {
        if (SetProperty(ref _transmitMode, mode))
        {
            await SyncTransmitModeAsync(mode, cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task ToggleMuteAsync(CancellationToken cancellationToken = default)
    {
        if (_transport.IsDeafened)
        {
            return;
        }

        bool targetMuted = !_transport.IsMuted;
        await _transport.SetMutedAsync(targetMuted, cancellationToken).ConfigureAwait(false);
        if (!targetMuted
            && !_transport.IsDeafened
            && _transmitMode == TransmitMode.VoiceActivity
            && _transport.ConnectionState == VoiceConnectionState.Connected)
        {
            await TrySetTransmittingAsync(true, cancellationToken).ConfigureAwait(false);
        }
    }

    public Task ToggleDeafenAsync(CancellationToken cancellationToken = default) =>
        _transport.SetDeafenedAsync(!_transport.IsDeafened, cancellationToken);

    public async Task SetPushToTalkActiveAsync(bool active, CancellationToken cancellationToken = default)
    {
        if (_transport.ConnectionState != VoiceConnectionState.Connected)
        {
            return;
        }

        if (active && (_transport.IsMuted || _transport.IsDeafened))
        {
            return;
        }

        await TrySetTransmittingAsync(active, cancellationToken).ConfigureAwait(false);
    }

    public void DismissToast() => LatestToast = null;

    public void Dispose()
    {
        _transport.StateChanged -= OnTransportStateChanged;
    }

    private void ApplyChannels(IReadOnlyList<Channel> channels)
    {
        Channels = channels;
        RebuildFilteredTree();
    }

    private void RebuildFilteredTree()
    {
        if (_channels.Count == 0)
        {
            ChannelTree = [];
            FlatChannels = [];
            return;
        }

        IReadOnlyList<Channel> filtered = FilterChannels(_channels, _searchQuery);
        (IReadOnlyList<ChannelNode> tree, IReadOnlyList<FlatChannelEntry> flat) = BuildAndFlattenChannels(
            filtered,
            MumboCoreNative.BuildChannelTree,
            MumboCoreNative.FlattenChannelTree);
        ChannelTree = tree;
        FlatChannels = flat;
    }

    internal static (IReadOnlyList<ChannelNode> Tree, IReadOnlyList<FlatChannelEntry> Flat) BuildAndFlattenChannels(
        IReadOnlyList<Channel> channels,
        Func<IReadOnlyList<Channel>, IReadOnlyList<ChannelNode>> buildNative,
        Func<IReadOnlyList<Channel>, IReadOnlyList<FlatChannelEntry>> flattenNative)
    {
        ArgumentNullException.ThrowIfNull(channels);
        ArgumentNullException.ThrowIfNull(buildNative);
        ArgumentNullException.ThrowIfNull(flattenNative);

        try
        {
            IReadOnlyList<ChannelNode> nativeTree = buildNative(channels);
            IReadOnlyList<FlatChannelEntry> nativeFlat = flattenNative(channels);
            return (nativeTree, nativeFlat);
        }
        catch (Exception ex) when (ex is DllNotFoundException or BadImageFormatException)
        {
            IReadOnlyList<ChannelNode> fallbackTree = BuildChannelTreeManaged(channels);
            IReadOnlyList<FlatChannelEntry> fallbackFlat = FlattenChannelTreeManaged(fallbackTree);
            return (fallbackTree, fallbackFlat);
        }
    }

    /// <summary>
    /// Managed fallback matching <c>mumbo-core</c> <c>build_channel_tree</c>:
    /// orphans become roots, siblings sort by <c>(position, lower(name), name, id)</c>,
    /// and cycles are broken via a per-path visiting set.
    /// </summary>
    internal static IReadOnlyList<ChannelNode> BuildChannelTreeManaged(IReadOnlyList<Channel> channels)
    {
        ArgumentNullException.ThrowIfNull(channels);
        var knownIds = new HashSet<string>(channels.Select(c => c.Id), StringComparer.Ordinal);
        var roots = new List<Channel>();
        var byParent = new Dictionary<string, List<Channel>>(StringComparer.Ordinal);

        foreach (Channel channel in channels)
        {
            if (channel.ParentId is { } parentId && knownIds.Contains(parentId))
            {
                if (!byParent.TryGetValue(parentId, out List<Channel>? list))
                {
                    list = [];
                    byParent[parentId] = list;
                }

                list.Add(channel);
            }
            else
            {
                roots.Add(channel);
            }
        }

        var placed = new HashSet<string>(StringComparer.Ordinal);
        List<ChannelNode> tree = BuildChildren(roots, byParent, placed);

        var remaining = channels.Where(c => !placed.Contains(c.Id)).ToList();
        remaining.Sort(CompareChannels);
        foreach (Channel channel in remaining)
        {
            ChannelNode? node = BuildSubtree(channel, byParent, placed);
            if (node is not null)
            {
                tree.Add(node);
            }
        }

        return tree;
    }

    /// <summary>
    /// Managed fallback matching <c>mumbo-core</c> <c>flatten_channel_tree</c>
    /// pre-order traversal with depth information.
    /// </summary>
    internal static IReadOnlyList<FlatChannelEntry> FlattenChannelTreeManaged(IReadOnlyList<ChannelNode> nodes)
    {
        ArgumentNullException.ThrowIfNull(nodes);
        var output = new List<FlatChannelEntry>();
        Walk(nodes, depth: 0, output);
        return output;

        static void Walk(IReadOnlyList<ChannelNode> current, int depth, List<FlatChannelEntry> output)
        {
            foreach (ChannelNode node in current)
            {
                output.Add(new FlatChannelEntry(node.Channel, depth));
                Walk(node.Children, depth + 1, output);
            }
        }
    }

    private static ChannelNode? BuildSubtree(
        Channel channel,
        Dictionary<string, List<Channel>> byParent,
        HashSet<string> placed)
    {
        if (!placed.Add(channel.Id))
        {
            return null;
        }

        IReadOnlyList<ChannelNode> children = byParent.TryGetValue(channel.Id, out List<Channel>? childItems)
            ? BuildChildren(childItems, byParent, placed)
            : [];
        return new ChannelNode(channel, children);
    }

    private static List<ChannelNode> BuildChildren(
        List<Channel> items,
        Dictionary<string, List<Channel>> byParent,
        HashSet<string> placed)
    {
        var sorted = new List<Channel>(items);
        sorted.Sort(CompareChannels);

        var nodes = new List<ChannelNode>(sorted.Count);
        foreach (Channel channel in sorted)
        {
            ChannelNode? node = BuildSubtree(channel, byParent, placed);
            if (node is not null)
            {
                nodes.Add(node);
            }
        }

        return nodes;
    }

    private static int CompareChannels(Channel a, Channel b)
    {
        int byPosition = a.Position.CompareTo(b.Position);
        if (byPosition != 0)
        {
            return byPosition;
        }

        int byLowerName = string.CompareOrdinal(a.Name.ToLowerInvariant(), b.Name.ToLowerInvariant());
        if (byLowerName != 0)
        {
            return byLowerName;
        }

        return string.CompareOrdinal(a.Id, b.Id);
    }

    private static IReadOnlyList<Channel> FilterChannels(IReadOnlyList<Channel> channels, string query)
    {
        if (string.IsNullOrWhiteSpace(query))
        {
            return channels;
        }

        string trimmed = query.Trim();
        var byId = channels.ToDictionary(c => c.Id, StringComparer.Ordinal);
        var keep = new HashSet<string>(StringComparer.Ordinal);

        foreach (Channel channel in channels)
        {
            if (channel.Name.Contains(trimmed, StringComparison.OrdinalIgnoreCase)
                || channel.Description.Contains(trimmed, StringComparison.OrdinalIgnoreCase))
            {
                string? currentId = channel.Id;
                while (currentId is not null && keep.Add(currentId))
                {
                    currentId = byId.TryGetValue(currentId, out Channel? current)
                        ? current.ParentId
                        : null;
                }
            }
        }

        return channels.Where(c => keep.Contains(c.Id)).ToList();
    }

    private MumboApiClient RequireClient() =>
        _apiClient ?? throw new InvalidOperationException("Not connected to a Mumbo server.");

    private async Task SyncTransmitModeSafeAsync(TransmitMode mode)
    {
        try
        {
            await SyncTransmitModeAsync(mode, CancellationToken.None).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // Ignore cancellation triggered by unawaited mode switch.
        }
    }

    private async Task SyncTransmitModeAsync(TransmitMode mode, CancellationToken cancellationToken)
    {
        if (_transmitMode != mode || _transport.ConnectionState != VoiceConnectionState.Connected)
        {
            return;
        }

        bool shouldTransmit = mode == TransmitMode.VoiceActivity
            && !_transport.IsMuted
            && !_transport.IsDeafened;
        await TrySetTransmittingAsync(shouldTransmit, cancellationToken).ConfigureAwait(false);
    }

    private async Task<bool> TrySetTransmittingAsync(
        bool transmitting,
        CancellationToken cancellationToken = default,
        string? context = null)
    {
        try
        {
            await _transport.SetTransmittingAsync(transmitting, cancellationToken).ConfigureAwait(false);
            return true;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            string action = transmitting ? "start microphone transmission" : "stop microphone transmission";
            string message = string.IsNullOrWhiteSpace(context)
                ? $"Failed to {action}: {ex.Message}"
                : $"{context} Failed to {action}: {ex.Message}";
            PushToast("Microphone error", message, ToastSeverity.Error);
            return false;
        }
    }

    private void PushToast(string title, string message, ToastSeverity severity) =>
        LatestToast = new ToastMessage(title, message, severity);

    private void OnTransportStateChanged(object? sender, EventArgs e)
    {
        OnPropertyChanged(nameof(VoiceState));
        OnPropertyChanged(nameof(ActiveChannelId));
        OnPropertyChanged(nameof(IsMuted));
        OnPropertyChanged(nameof(IsDeafened));
        OnPropertyChanged(nameof(IsTransmitting));
        OnPropertyChanged(nameof(Participants));
    }

    private bool SetProperty<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
        {
            return false;
        }

        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}
