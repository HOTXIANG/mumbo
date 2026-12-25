using System.Globalization;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Windows.Services;
using WinRT.Interop;

namespace Mumbo.Windows.Views;

/// <summary>Submitted chat message payload with optional uploaded attachment IDs.</summary>
public sealed record MessageSubmitRequest(
    string Body,
    IReadOnlyList<string> AttachmentIds);

/// <summary>Gallery presentation request triggered when clicking an inline attachment thumbnail.</summary>
public sealed record AttachmentGalleryRequest(
    IReadOnlyList<string> AttachmentIds,
    int InitialIndex);

/// <summary>
/// NeoMumble-aligned per-channel messages pane with channel header, unread/jump-to-latest pill,
/// grouped glass chat bubbles (local right-aligned tinted, remote left-aligned neutral, centered
/// system capsules), inline attachment previews, empty state, pending image strip, and multiline
/// glass composer (Enter sends, Shift+Enter newline, Ctrl+V paste, drag-and-drop).
/// </summary>
public sealed partial class MessagesPane : UserControl
{
    private const double AutoScrollThresholdPx = 24.0;
    private const double MaxBubbleWidth = 520.0;
    private const double AttachmentCardWidth = 220.0;
    private const double AttachmentCardHeight = 150.0;
    private const double PendingThumbSize = 56.0;
    private const long MaxRawFileBytes = 32L * 1024L * 1024L;

    private static readonly HashSet<string> AllowedImageExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".png",
        ".jpg",
        ".jpeg",
        ".gif",
        ".webp",
    };

    private enum PendingAttachmentState
    {
        Compressing,
        Uploading,
        Ready,
        Failed,
    }

    private sealed class PendingAttachmentItem
    {
        public string LocalId { get; } = Guid.NewGuid().ToString("N");
        public required byte[] RawBytes { get; init; }
        public required string FileName { get; init; }
        public PendingAttachmentState State { get; set; } = PendingAttachmentState.Compressing;
        public AttachmentResponse? Uploaded { get; set; }
        public BitmapImage? Thumbnail { get; set; }
        public string? ErrorMessage { get; set; }
        public CancellationTokenSource? Cts { get; set; }
    }

    private readonly SolidColorBrush _localBubbleBg;
    private readonly SolidColorBrush _localBubbleBorder;
    private readonly SolidColorBrush _remoteBubbleBg;
    private readonly SolidColorBrush _remoteBubbleBorder;
    private readonly SolidColorBrush _systemCapsuleBg;
    private readonly SolidColorBrush _systemCapsuleBorder;
    private readonly SolidColorBrush _senderPillBg;
    private readonly SolidColorBrush _avatarBg;
    private readonly SolidColorBrush _primaryTextBrush;
    private readonly SolidColorBrush _whiteBrush;
    private readonly SolidColorBrush _mutedTextBrush;
    private readonly SolidColorBrush _tertiaryTextBrush;
    private readonly SolidColorBrush _localSenderBrush;
    private readonly SolidColorBrush _attachmentPlaceholderBg;
    private readonly SolidColorBrush _attachmentBorderBrush;
    private readonly SolidColorBrush _failedOverlayBg;
    private readonly SolidColorBrush _removeBadgeBg;
    private readonly SolidColorBrush _uploadingOverlayBg;

    private readonly List<ChatMessage> _messages = new();
    private readonly List<PendingAttachmentItem> _pendingAttachments = new();
    private CancellationTokenSource _thumbnailLoadCts = new();
    private string _channelName = string.Empty;
    private string? _localIdentity;
    private string? _placeholderOverride;
    private bool _isConnected;
    private bool _isAtBottom = true;
    private int _unreadCount;

    private ChatMessage? _lastRenderedMessage;
    private StackPanel? _lastGroupStack;
    private TextBlock? _lastGroupTimestampText;
    private string? _lastGroupTimestampLabel;

    /// <summary>
    /// Raised when the user submits a non-empty text message (legacy text-only event).
    /// </summary>
    public event EventHandler<string>? MessageSubmitted;

    /// <summary>
    /// Raised when the user submits a message with text and/or uploaded image attachments.
    /// </summary>
    public event EventHandler<MessageSubmitRequest>? MessageWithAttachmentsSubmitted;

    /// <summary>
    /// Raised when the user clicks an inline image attachment thumbnail to open the gallery.
    /// </summary>
    public event EventHandler<AttachmentGalleryRequest>? AttachmentGalleryRequested;

    /// <summary>
    /// Provides the host window HWND required to initialize <c>FileOpenPicker</c>.
    /// </summary>
    public Func<nint>? WindowHandleProvider { get; set; }

    /// <summary>
    /// Callback invoked to upload a compressed image payload to the Mumbo control plane.
    /// </summary>
    public Func<byte[], string, string, CancellationToken, Task<AttachmentResponse>>? UploadAttachmentAsync { get; set; }

    /// <summary>
    /// Callback invoked to fetch cached or authenticated thumbnail bytes for an attachment ID.
    /// </summary>
    public Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? LoadAttachmentBytesAsync { get; set; }

    /// <summary>
    /// Gets or sets the local participant identity used to align and tint outgoing bubbles.
    /// </summary>
    public string? LocalIdentity
    {
        get => _localIdentity;
        set => _localIdentity = value;
    }

    public MessagesPane()
    {
        InitializeComponent();

        _localBubbleBg = BrushFromArgb(0xD9, 0x0A, 0x84, 0xFF);
        _localBubbleBorder = BrushFromArgb(0x40, 0x64, 0xD2, 0xFF);
        _remoteBubbleBg = BrushFromArgb(0xB3, 0x2B, 0x2D, 0x31);
        _remoteBubbleBorder = BrushFromArgb(0x1F, 0xFF, 0xFF, 0xFF);
        _systemCapsuleBg = BrushFromArgb(0x80, 0x2B, 0x2D, 0x31);
        _systemCapsuleBorder = BrushFromArgb(0x1A, 0xFF, 0xFF, 0xFF);
        _senderPillBg = BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF);
        _avatarBg = BrushFromArgb(0xFF, 0x38, 0x3A, 0x40);
        _primaryTextBrush = BrushFromArgb(0xFF, 0xF5, 0xF5, 0xF7);
        _whiteBrush = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF);
        _mutedTextBrush = BrushFromArgb(0xFF, 0xA1, 0xA1, 0xAA);
        _tertiaryTextBrush = BrushFromArgb(0x99, 0x8E, 0x8E, 0x93);
        _localSenderBrush = BrushFromArgb(0xFF, 0x64, 0xD2, 0xFF);
        _attachmentPlaceholderBg = BrushFromArgb(0x33, 0x8E, 0x8E, 0x93);
        _attachmentBorderBrush = BrushFromArgb(0x1A, 0xFF, 0xFF, 0xFF);
        _failedOverlayBg = BrushFromArgb(0xB8, 0xFF, 0x45, 0x3A);
        _removeBadgeBg = BrushFromArgb(0xCC, 0x00, 0x00, 0x00);
        _uploadingOverlayBg = BrushFromArgb(0x80, 0x00, 0x00, 0x00);

        UpdateEmptyStateVisuals();
        UpdateComposerState();
    }

    /// <summary>
    /// Updates the channel header title and optional topic/description snippet.
    /// </summary>
    public void SetHeader(string channelName, string? topic = null)
    {
        _channelName = string.IsNullOrWhiteSpace(channelName) ? string.Empty : channelName.Trim();
        ChannelNameText.Text = string.IsNullOrEmpty(_channelName) ? "No channel selected" : _channelName;

        string trimmedTopic = topic?.Trim() ?? string.Empty;
        ChannelTopicText.Text = trimmedTopic;
        ChannelTopicText.Visibility = string.IsNullOrEmpty(trimmedTopic)
            ? Visibility.Collapsed
            : Visibility.Visible;

        UpdateEmptyStateVisuals();
        UpdateComposerState();
    }

    /// <summary>
    /// Replaces the displayed message history and scrolls to the latest message.
    /// </summary>
    public void SetMessages(IEnumerable<ChatMessage>? messages, string? localIdentity = null)
    {
        if (localIdentity is not null)
        {
            _localIdentity = localIdentity;
        }

        _messages.Clear();
        if (messages is not null)
        {
            _messages.AddRange(messages);
        }

        _unreadCount = 0;
        _isAtBottom = true;
        RebuildMessageList();
        UpdateEmptyStateVisuals();
        UpdateJumpToLatestVisual();

        if (_messages.Count > 0)
        {
            ScrollToBottom(disableAnimation: true);
        }
    }

    /// <summary>
    /// Appends a single message to the feed, grouping consecutive bubbles from the same sender.
    /// Auto-scrolls when already at the bottom or for local messages; otherwise increments the unread pill.
    /// </summary>
    public void AppendMessage(ChatMessage message, string? localIdentity = null)
    {
        ArgumentNullException.ThrowIfNull(message);

        if (localIdentity is not null)
        {
            _localIdentity = localIdentity;
        }

        _messages.Add(message);
        AppendMessageVisual(message);
        UpdateEmptyStateVisuals();

        bool isLocal = IsLocalMessage(message);
        if (_isAtBottom || isLocal)
        {
            _unreadCount = 0;
            ScrollToBottom(disableAnimation: false);
        }
        else
        {
            _unreadCount++;
        }

        UpdateJumpToLatestVisual();
    }

    /// <summary>
    /// Enables or disables the message composer based on channel/server connection state.
    /// </summary>
    public void SetConnected(bool isConnected, string? placeholderOverride = null)
    {
        _isConnected = isConnected;
        _placeholderOverride = placeholderOverride;
        UpdateComposerState();
        UpdateEmptyStateVisuals();
    }

    /// <summary>
    /// Clears the composer text input and updates the send button state.
    /// </summary>
    public void ClearComposer()
    {
        ComposerTextBox.Text = string.Empty;
        UpdateSendButtonEnabled();
    }

    /// <summary>
    /// Cancels in-flight uploads and clears the pending-attachment thumbnail strip.
    /// </summary>
    public void ClearPendingAttachments()
    {
        foreach (PendingAttachmentItem item in _pendingAttachments)
        {
            CancelPendingItem(item);
            item.Thumbnail = null;
        }

        _pendingAttachments.Clear();
        RebuildPendingAttachmentsStrip();
        UpdateSendButtonEnabled();
    }

    /// <summary>
    /// Cancels any active thumbnail downloads and pending uploads during window teardown.
    /// </summary>
    public void CancelPendingLoads()
    {
        ResetThumbnailLoadCts();
        ClearPendingAttachments();
    }

    private void ResetThumbnailLoadCts()
    {
        CancellationTokenSource oldCts = _thumbnailLoadCts;
        _thumbnailLoadCts = new CancellationTokenSource();
        try
        {
            oldCts.Cancel();
        }
        catch (ObjectDisposedException)
        {
        }

        oldCts.Dispose();
    }

    private void RebuildMessageList()
    {
        ResetThumbnailLoadCts();
        MessagesListPanel.Children.Clear();
        _lastRenderedMessage = null;
        _lastGroupStack = null;
        _lastGroupTimestampText = null;
        _lastGroupTimestampLabel = null;

        foreach (ChatMessage message in _messages)
        {
            AppendMessageVisual(message);
        }
    }

    private void AppendMessageVisual(ChatMessage message)
    {
        string timestampLabel = WorkspaceFormatting.FormatChatTimestamp(message.SentAt);

        if (message.IsSystem)
        {
            MessagesListPanel.Children.Add(CreateSystemCapsule(message, timestampLabel));
            _lastRenderedMessage = message;
            _lastGroupStack = null;
            _lastGroupTimestampText = null;
            _lastGroupTimestampLabel = null;
            return;
        }

        bool isLocal = IsLocalMessage(message);
        bool canAppendToLastGroup =
            _lastRenderedMessage is not null &&
            !_lastRenderedMessage.IsSystem &&
            _lastGroupStack is not null &&
            string.Equals(_lastRenderedMessage.SenderIdentity, message.SenderIdentity, StringComparison.Ordinal);

        if (canAppendToLastGroup && _lastGroupStack is not null)
        {
            if (_lastGroupTimestampText is not null &&
                string.Equals(_lastGroupTimestampLabel, timestampLabel, StringComparison.Ordinal))
            {
                _lastGroupStack.Children.Remove(_lastGroupTimestampText);
            }

            _lastGroupStack.Children.Add(CreateBubbleBorder(message, isLocal));
            TextBlock newTimestamp = CreateTimestampText(timestampLabel, isLocal);
            _lastGroupStack.Children.Add(newTimestamp);

            _lastRenderedMessage = message;
            _lastGroupTimestampText = newTimestamp;
            _lastGroupTimestampLabel = timestampLabel;
            return;
        }

        var groupStack = new StackPanel
        {
            Spacing = 4,
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
        };

        groupStack.Children.Add(CreateSenderHeader(message, isLocal));
        groupStack.Children.Add(CreateBubbleBorder(message, isLocal));

        TextBlock timestampText = CreateTimestampText(timestampLabel, isLocal);
        groupStack.Children.Add(timestampText);

        var rowContainer = new Grid
        {
            Margin = isLocal ? new Thickness(48, 0, 0, 0) : new Thickness(0, 0, 48, 0),
        };
        rowContainer.Children.Add(groupStack);

        MessagesListPanel.Children.Add(rowContainer);

        _lastRenderedMessage = message;
        _lastGroupStack = groupStack;
        _lastGroupTimestampText = timestampText;
        _lastGroupTimestampLabel = timestampLabel;
    }

    private Border CreateSystemCapsule(ChatMessage message, string timestampLabel)
    {
        var contentGrid = new Grid
        {
            ColumnSpacing = 10,
        };
        contentGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        contentGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var bodyText = new TextBlock
        {
            Text = message.Body,
            FontSize = 12,
            Foreground = _mutedTextBrush,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(bodyText, 0);

        var timeText = new TextBlock
        {
            Text = timestampLabel,
            FontSize = 10,
            Foreground = _tertiaryTextBrush,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(timeText, 1);

        contentGrid.Children.Add(bodyText);
        contentGrid.Children.Add(timeText);

        return new Border
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            MaxWidth = MaxBubbleWidth,
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(14, 7, 14, 7),
            Background = _systemCapsuleBg,
            BorderBrush = _systemCapsuleBorder,
            BorderThickness = new Thickness(1),
            Child = contentGrid,
        };
    }

    private Border CreateSenderHeader(ChatMessage message, bool isLocal)
    {
        string displayName = string.IsNullOrWhiteSpace(message.SenderDisplayName)
            ? message.SenderIdentity
            : message.SenderDisplayName;
        string initial = WorkspaceFormatting.GetAvatarInitial(message.SenderDisplayName, message.SenderIdentity);

        var avatar = new Border
        {
            Width = 20,
            Height = 20,
            CornerRadius = new CornerRadius(10),
            Background = _avatarBg,
            Child = new TextBlock
            {
                Text = initial,
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = _primaryTextBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };

        var nameText = new TextBlock
        {
            Text = displayName,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = isLocal ? _localSenderBrush : _mutedTextBrush,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var headerContent = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (isLocal)
        {
            headerContent.Children.Add(nameText);
            headerContent.Children.Add(avatar);
        }
        else
        {
            headerContent.Children.Add(avatar);
            headerContent.Children.Add(nameText);
        }

        return new Border
        {
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            CornerRadius = new CornerRadius(12),
            Padding = isLocal ? new Thickness(10, 3, 4, 3) : new Thickness(4, 3, 10, 3),
            Background = _senderPillBg,
            Margin = new Thickness(0, 0, 0, 2),
            Child = headerContent,
        };
    }

    private Border CreateBubbleBorder(ChatMessage message, bool isLocal)
    {
        bool hasText = !string.IsNullOrEmpty(message.Body);
        IReadOnlyList<string>? attachmentIds = message.AttachmentIds;
        bool hasAttachments = attachmentIds is { Count: > 0 };

        UIElement child;
        if (!hasAttachments)
        {
            child = new TextBlock
            {
                Text = message.Body,
                FontSize = 13,
                Foreground = isLocal ? _whiteBrush : _primaryTextBrush,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true,
            };
        }
        else
        {
            var stack = new StackPanel { Spacing = 6 };
            if (hasText)
            {
                stack.Children.Add(new TextBlock
                {
                    Text = message.Body,
                    FontSize = 13,
                    Foreground = isLocal ? _whiteBrush : _primaryTextBrush,
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true,
                });
            }

            IReadOnlyList<string> orderedIds = attachmentIds!;
            for (int i = 0; i < orderedIds.Count; i++)
            {
                stack.Children.Add(CreateAttachmentCard(orderedIds, i));
            }

            child = stack;
        }

        return new Border
        {
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            MaxWidth = MaxBubbleWidth,
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(12, 8, 12, 8),
            Background = isLocal ? _localBubbleBg : _remoteBubbleBg,
            BorderBrush = isLocal ? _localBubbleBorder : _remoteBubbleBorder,
            BorderThickness = new Thickness(1),
            Child = child,
        };
    }

    private Button CreateAttachmentCard(IReadOnlyList<string> orderedIds, int index)
    {
        string attachmentId = orderedIds[index];
        var image = new Image
        {
            Width = AttachmentCardWidth,
            Height = AttachmentCardHeight,
            Stretch = Stretch.UniformToFill,
            Visibility = Visibility.Collapsed,
        };

        var loadingRing = new ProgressRing
        {
            Width = 22,
            Height = 22,
            IsActive = true,
            Foreground = _whiteBrush,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var failurePanel = new StackPanel
        {
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
            Children =
            {
                new FontIcon
                {
                    Glyph = "\uEB9F",
                    FontSize = 20,
                    Foreground = _mutedTextBrush,
                    HorizontalAlignment = HorizontalAlignment.Center,
                },
                new TextBlock
                {
                    Text = "Failed to load",
                    FontSize = 11,
                    Foreground = _mutedTextBrush,
                    HorizontalAlignment = HorizontalAlignment.Center,
                },
            },
        };

        var cardGrid = new Grid
        {
            Width = AttachmentCardWidth,
            Height = AttachmentCardHeight,
        };
        cardGrid.Children.Add(image);
        cardGrid.Children.Add(loadingRing);
        cardGrid.Children.Add(failurePanel);

        var cardBorder = new Border
        {
            Width = AttachmentCardWidth,
            Height = AttachmentCardHeight,
            CornerRadius = new CornerRadius(12),
            Background = _attachmentPlaceholderBg,
            BorderBrush = _attachmentBorderBrush,
            BorderThickness = new Thickness(1),
            Child = cardGrid,
        };

        var button = new Button
        {
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
            Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0, 0, 0, 0)),
            CornerRadius = new CornerRadius(12),
            HorizontalAlignment = HorizontalAlignment.Left,
            Content = cardBorder,
        };
        AutomationProperties.SetName(button, "Image attachment");
        ToolTipService.SetToolTip(button, "Open image gallery");
        button.Click += (_, _) =>
        {
            AttachmentGalleryRequested?.Invoke(this, new AttachmentGalleryRequest(orderedIds, index));
        };

        _ = LoadAttachmentThumbnailAsync(attachmentId, image, loadingRing, failurePanel, _thumbnailLoadCts.Token);
        return button;
    }

    private async Task LoadAttachmentThumbnailAsync(
        string attachmentId,
        Image targetImage,
        ProgressRing loadingRing,
        StackPanel failurePanel,
        CancellationToken cancellationToken)
    {
        Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? loader = LoadAttachmentBytesAsync;
        if (loader is null || !AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            loadingRing.IsActive = false;
            loadingRing.Visibility = Visibility.Collapsed;
            failurePanel.Visibility = Visibility.Visible;
            return;
        }

        try
        {
            byte[] bytes = await loader(attachmentId, AttachmentVariant.Thumb, cancellationToken);
            if (cancellationToken.IsCancellationRequested)
            {
                return;
            }

            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(bytes, cancellationToken);
            if (cancellationToken.IsCancellationRequested)
            {
                return;
            }

            targetImage.Source = bitmap;
            targetImage.Visibility = Visibility.Visible;
            loadingRing.IsActive = false;
            loadingRing.Visibility = Visibility.Collapsed;
            failurePanel.Visibility = Visibility.Collapsed;
        }
        catch (OperationCanceledException)
        {
            // View switched or refreshed before load completed.
        }
        catch (Exception)
        {
            if (!cancellationToken.IsCancellationRequested)
            {
                loadingRing.IsActive = false;
                loadingRing.Visibility = Visibility.Collapsed;
                failurePanel.Visibility = Visibility.Visible;
            }
        }
    }

    private TextBlock CreateTimestampText(string timestampLabel, bool isLocal)
    {
        return new TextBlock
        {
            Text = timestampLabel,
            FontSize = 10,
            Foreground = _tertiaryTextBrush,
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Margin = new Thickness(4, 0, 4, 0),
        };
    }

    private bool IsLocalMessage(ChatMessage message) =>
        !string.IsNullOrWhiteSpace(_localIdentity) &&
        string.Equals(message.SenderIdentity, _localIdentity, StringComparison.Ordinal);

    private void UpdateEmptyStateVisuals()
    {
        bool hasMessages = _messages.Count > 0;
        EmptyStatePanel.Visibility = hasMessages ? Visibility.Collapsed : Visibility.Visible;
        MessagesListPanel.Visibility = hasMessages ? Visibility.Visible : Visibility.Collapsed;

        if (hasMessages)
        {
            return;
        }

        if (string.IsNullOrEmpty(_channelName))
        {
            EmptyStateTitleText.Text = "No messages yet";
            EmptyStateSubtitleText.Text = _isConnected
                ? "Select a channel to view or send messages."
                : "Connect to a server and join a channel to start chatting.";
        }
        else if (_isConnected)
        {
            EmptyStateTitleText.Text = $"No messages in #{_channelName} yet";
            EmptyStateSubtitleText.Text = "Be the first to say hello in this channel.";
        }
        else
        {
            EmptyStateTitleText.Text = $"#{_channelName}";
            EmptyStateSubtitleText.Text = $"Join #{_channelName} to chat with participants in this room.";
        }
    }

    private void UpdateComposerState()
    {
        ComposerTextBox.IsEnabled = _isConnected;
        AttachImageButton.IsEnabled = _isConnected && _pendingAttachments.Count < AttachmentUploadLimits.MaxAttachmentsPerMessage;

        if (!string.IsNullOrWhiteSpace(_placeholderOverride))
        {
            ComposerTextBox.PlaceholderText = _placeholderOverride;
        }
        else if (_isConnected)
        {
            ComposerTextBox.PlaceholderText = string.IsNullOrEmpty(_channelName)
                ? "Type a message..."
                : $"Message #{_channelName}...";
        }
        else
        {
            ComposerTextBox.PlaceholderText = string.IsNullOrEmpty(_channelName)
                ? "Join a channel to send messages..."
                : $"Join #{_channelName} to send messages...";
        }

        UpdateSendButtonEnabled();
    }

    private void UpdateSendButtonEnabled()
    {
        bool hasText = !string.IsNullOrWhiteSpace(ComposerTextBox.Text);
        bool hasReadyAttachments = _pendingAttachments.Any(p => p.State == PendingAttachmentState.Ready && p.Uploaded is not null);
        bool hasInFlight = _pendingAttachments.Any(p => p.State is PendingAttachmentState.Compressing or PendingAttachmentState.Uploading);
        SendButton.IsEnabled = _isConnected && !hasInFlight && (hasText || hasReadyAttachments);
        AttachImageButton.IsEnabled = _isConnected && _pendingAttachments.Count < AttachmentUploadLimits.MaxAttachmentsPerMessage;
    }

    private void UpdateJumpToLatestVisual()
    {
        bool shouldShow = !_isAtBottom && _messages.Count > 0;
        JumpToLatestButton.Visibility = shouldShow ? Visibility.Visible : Visibility.Collapsed;

        if (!shouldShow)
        {
            return;
        }

        if (_unreadCount > 0)
        {
            JumpToLatestText.Text = _unreadCount == 1 ? "New message" : "New messages";
            UnreadCountText.Text = _unreadCount > 99
                ? "99+"
                : _unreadCount.ToString(CultureInfo.InvariantCulture);
            UnreadCountBadge.Visibility = Visibility.Visible;
        }
        else
        {
            JumpToLatestText.Text = "Jump to latest";
            UnreadCountBadge.Visibility = Visibility.Collapsed;
        }
    }

    private void ScrollToBottom(bool disableAnimation)
    {
        if (DispatcherQueue is not null)
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                MessagesScrollViewer.UpdateLayout();
                MessagesScrollViewer.ChangeView(null, MessagesScrollViewer.ScrollableHeight, null, disableAnimation);
                _isAtBottom = true;
                _unreadCount = 0;
                UpdateJumpToLatestVisual();
            });
        }
        else
        {
            MessagesScrollViewer.UpdateLayout();
            MessagesScrollViewer.ChangeView(null, MessagesScrollViewer.ScrollableHeight, null, disableAnimation);
            _isAtBottom = true;
            _unreadCount = 0;
            UpdateJumpToLatestVisual();
        }
    }

    private void TrySubmitComposer()
    {
        if (!_isConnected)
        {
            return;
        }

        bool hasInFlight = _pendingAttachments.Any(p => p.State is PendingAttachmentState.Compressing or PendingAttachmentState.Uploading);
        if (hasInFlight)
        {
            return;
        }

        string trimmed = ComposerTextBox.Text.Trim();
        List<string> readyIds = _pendingAttachments
            .Where(p => p.State == PendingAttachmentState.Ready && p.Uploaded is not null)
            .Select(p => p.Uploaded!.Id)
            .ToList();

        if (string.IsNullOrEmpty(trimmed) && readyIds.Count == 0)
        {
            return;
        }

        if (MessageWithAttachmentsSubmitted is not null)
        {
            MessageWithAttachmentsSubmitted.Invoke(this, new MessageSubmitRequest(trimmed, readyIds));
        }
        else if (!string.IsNullOrEmpty(trimmed))
        {
            MessageSubmitted?.Invoke(this, trimmed);
            ClearComposer();
        }
    }

    private async void AttachImageButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_isConnected || _pendingAttachments.Count >= AttachmentUploadLimits.MaxAttachmentsPerMessage)
        {
            return;
        }

        nint hwnd = WindowHandleProvider?.Invoke() ?? 0;
        if (hwnd == 0)
        {
            return;
        }

        try
        {
            var picker = new global::Windows.Storage.Pickers.FileOpenPicker
            {
                ViewMode = global::Windows.Storage.Pickers.PickerViewMode.Thumbnail,
                SuggestedStartLocation = global::Windows.Storage.Pickers.PickerLocationId.PicturesLibrary,
            };
            picker.FileTypeFilter.Add(".png");
            picker.FileTypeFilter.Add(".jpg");
            picker.FileTypeFilter.Add(".jpeg");
            picker.FileTypeFilter.Add(".gif");
            picker.FileTypeFilter.Add(".webp");
            InitializeWithWindow.Initialize(picker, hwnd);

            IReadOnlyList<global::Windows.Storage.StorageFile>? files = await picker.PickMultipleFilesAsync();
            if (files is { Count: > 0 })
            {
                await EnqueueStorageFilesAsync(files);
            }
        }
        catch (Exception)
        {
            // Picker cancellation or restricted environment; ignore gracefully.
        }
    }

    private void PaneRootGrid_DragOver(object sender, DragEventArgs e)
    {
        if (!_isConnected || !e.DataView.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = global::Windows.ApplicationModel.DataTransfer.DataPackageOperation.None;
            DropOverlay.Visibility = Visibility.Collapsed;
            return;
        }

        e.AcceptedOperation = global::Windows.ApplicationModel.DataTransfer.DataPackageOperation.Copy;
        if (e.DragUIOverride is not null)
        {
            e.DragUIOverride.Caption = "Drop images to attach";
            e.DragUIOverride.IsCaptionVisible = true;
            e.DragUIOverride.IsGlyphVisible = true;
        }

        DropOverlay.Visibility = Visibility.Visible;
    }

    private void PaneRootGrid_DragLeave(object sender, DragEventArgs e)
    {
        DropOverlay.Visibility = Visibility.Collapsed;
    }

    private async void PaneRootGrid_Drop(object sender, DragEventArgs e)
    {
        DropOverlay.Visibility = Visibility.Collapsed;
        if (!_isConnected || !e.DataView.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems))
        {
            return;
        }

        DragOperationDeferral deferral = e.GetDeferral();
        try
        {
            IReadOnlyList<global::Windows.Storage.IStorageItem> items = await e.DataView.GetStorageItemsAsync();
            var files = items.OfType<global::Windows.Storage.StorageFile>().ToList();
            if (files.Count > 0)
            {
                await EnqueueStorageFilesAsync(files);
            }
        }
        catch (Exception)
        {
            // Ignore unreadable drop items.
        }
        finally
        {
            deferral.Complete();
        }
    }

    private async Task<bool> TryHandleClipboardPasteAsync(global::Windows.ApplicationModel.DataTransfer.DataPackageView content)
    {
        try
        {
            if (content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.Bitmap))
            {
                global::Windows.Storage.Streams.RandomAccessStreamReference bitmapRef = await content.GetBitmapAsync();
                using global::Windows.Storage.Streams.IRandomAccessStreamWithContentType stream = await bitmapRef.OpenReadAsync();
                byte[] bytes = await ReadStreamBoundedAsync(stream, MaxRawFileBytes);
                if (bytes.Length > 0)
                {
                    EnqueuePendingImage(bytes, $"paste-{DateTimeOffset.Now:yyyyMMdd-HHmmss}.png");
                    return true;
                }
            }
            else if (content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems))
            {
                IReadOnlyList<global::Windows.Storage.IStorageItem> items = await content.GetStorageItemsAsync();
                var files = items.OfType<global::Windows.Storage.StorageFile>().ToList();
                if (files.Count > 0)
                {
                    await EnqueueStorageFilesAsync(files);
                    return true;
                }
            }
        }
        catch (Exception)
        {
            // Clipboard access can fail in restricted/headless sessions; ignore gracefully.
        }

        return false;
    }

    private async Task EnqueueStorageFilesAsync(IReadOnlyList<global::Windows.Storage.StorageFile> files)
    {
        int remaining = AttachmentUploadLimits.MaxAttachmentsPerMessage - _pendingAttachments.Count;
        if (remaining <= 0)
        {
            return;
        }

        foreach (global::Windows.Storage.StorageFile file in files)
        {
            if (remaining <= 0)
            {
                break;
            }

            string ext = Path.GetExtension(file.Name);
            if (!AllowedImageExtensions.Contains(ext))
            {
                continue;
            }

            try
            {
                using global::Windows.Storage.Streams.IRandomAccessStreamWithContentType stream = await file.OpenReadAsync();
                byte[] bytes = await ReadStreamBoundedAsync(stream, MaxRawFileBytes);
                if (bytes.Length > 0)
                {
                    EnqueuePendingImage(bytes, file.Name);
                    remaining--;
                }
            }
            catch (Exception)
            {
                // Skip unreadable or oversized files.
            }
        }
    }

    private static async Task<byte[]> ReadStreamBoundedAsync(
        global::Windows.Storage.Streams.IRandomAccessStream stream,
        long maxBytes)
    {
        stream.Seek(0);
        using Stream netStream = stream.AsStreamForRead();
        using var output = new MemoryStream();
        byte[] buffer = new byte[16 * 1024];
        long total = 0;

        while (true)
        {
            int read = await netStream.ReadAsync(buffer);
            if (read == 0)
            {
                break;
            }

            total += read;
            if (total > maxBytes)
            {
                throw new InvalidDataException("Image file exceeds local processing size limit.");
            }

            output.Write(buffer, 0, read);
        }

        return output.ToArray();
    }

    private void EnqueuePendingImage(byte[] rawBytes, string fileName)
    {
        if (_pendingAttachments.Count >= AttachmentUploadLimits.MaxAttachmentsPerMessage)
        {
            return;
        }

        var item = new PendingAttachmentItem
        {
            RawBytes = rawBytes,
            FileName = string.IsNullOrWhiteSpace(fileName) ? "image.jpg" : fileName,
            State = PendingAttachmentState.Compressing,
        };

        _pendingAttachments.Add(item);
        RebuildPendingAttachmentsStrip();
        UpdateSendButtonEnabled();
        _ = ProcessPendingAttachmentAsync(item);
    }

    private async Task ProcessPendingAttachmentAsync(PendingAttachmentItem item)
    {
        CancelPendingItem(item);
        var cts = new CancellationTokenSource();
        item.Cts = cts;
        item.ErrorMessage = null;
        item.Uploaded = null;
        item.State = PendingAttachmentState.Compressing;
        RebuildPendingAttachmentsStrip();
        UpdateSendButtonEnabled();

        try
        {
            CompressedImageResult compressed = await WindowsImageCompressor.CompressOffUiThreadAsync(
                item.RawBytes,
                item.FileName,
                cancellationToken: cts.Token);
            if (cts.IsCancellationRequested || !_pendingAttachments.Contains(item))
            {
                return;
            }

            try
            {
                item.Thumbnail = await WindowsImageCompressor.DecodeBitmapImageAsync(compressed.Data, cts.Token);
            }
            catch (Exception)
            {
                // Preview decode failure shouldn't block upload if image already compressed cleanly.
            }

            Func<byte[], string, string, CancellationToken, Task<AttachmentResponse>>? uploader = UploadAttachmentAsync;
            if (uploader is null)
            {
                throw new InvalidOperationException("Attachment uploader is not configured.");
            }

            item.State = PendingAttachmentState.Uploading;
            RebuildPendingAttachmentsStrip();
            UpdateSendButtonEnabled();

            AttachmentResponse uploaded = await uploader(
                compressed.Data,
                compressed.MimeType,
                compressed.FileName,
                cts.Token);
            if (cts.IsCancellationRequested || !_pendingAttachments.Contains(item))
            {
                return;
            }

            item.Uploaded = uploaded;
            item.State = PendingAttachmentState.Ready;
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch (Exception ex)
        {
            if (!_pendingAttachments.Contains(item))
            {
                return;
            }

            item.State = PendingAttachmentState.Failed;
            item.ErrorMessage = ex.Message;
        }
        finally
        {
            if (ReferenceEquals(item.Cts, cts))
            {
                item.Cts = null;
            }

            cts.Dispose();
        }

        RebuildPendingAttachmentsStrip();
        UpdateSendButtonEnabled();
    }

    private void RebuildPendingAttachmentsStrip()
    {
        PendingAttachmentsPanel.Children.Clear();
        if (_pendingAttachments.Count == 0)
        {
            PendingAttachmentsStrip.Visibility = Visibility.Collapsed;
            return;
        }

        PendingAttachmentsStrip.Visibility = Visibility.Visible;
        foreach (PendingAttachmentItem item in _pendingAttachments)
        {
            PendingAttachmentsPanel.Children.Add(CreatePendingThumbnailTile(item));
        }
    }

    private Grid CreatePendingThumbnailTile(PendingAttachmentItem item)
    {
        var tileGrid = new Grid
        {
            Width = PendingThumbSize,
            Height = PendingThumbSize,
        };

        var thumbBorder = new Border
        {
            Width = PendingThumbSize,
            Height = PendingThumbSize,
            CornerRadius = new CornerRadius(8),
            Background = _attachmentPlaceholderBg,
            BorderBrush = _attachmentBorderBrush,
            BorderThickness = new Thickness(1),
        };

        var innerGrid = new Grid();
        if (item.Thumbnail is not null)
        {
            innerGrid.Children.Add(new Image
            {
                Source = item.Thumbnail,
                Stretch = Stretch.UniformToFill,
            });
        }
        else
        {
            innerGrid.Children.Add(new FontIcon
            {
                Glyph = "\uEB9F",
                FontSize = 18,
                Foreground = _mutedTextBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            });
        }

        if (item.State is PendingAttachmentState.Compressing or PendingAttachmentState.Uploading)
        {
            innerGrid.Children.Add(new Border
            {
                Background = _uploadingOverlayBg,
                Child = new ProgressRing
                {
                    Width = 20,
                    Height = 20,
                    IsActive = true,
                    Foreground = _whiteBrush,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            });
        }
        else if (item.State == PendingAttachmentState.Failed)
        {
            var retryButton = new Button
            {
                Padding = new Thickness(0),
                BorderThickness = new Thickness(0),
                Background = _failedOverlayBg,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                Content = new FontIcon
                {
                    Glyph = "\uE72C",
                    FontSize = 16,
                    Foreground = _whiteBrush,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
            ToolTipService.SetToolTip(
                retryButton,
                string.IsNullOrWhiteSpace(item.ErrorMessage)
                    ? "Upload failed — click to retry"
                    : $"{item.ErrorMessage} — click to retry");
            AutomationProperties.SetName(retryButton, "Retry attachment upload");
            retryButton.Click += (_, _) => _ = ProcessPendingAttachmentAsync(item);
            innerGrid.Children.Add(retryButton);
        }

        thumbBorder.Child = innerGrid;
        tileGrid.Children.Add(thumbBorder);

        var removeButton = new Button
        {
            Width = 18,
            Height = 18,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius(9),
            Background = _removeBadgeBg,
            BorderThickness = new Thickness(0),
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(0, 2, 2, 0),
            Content = new FontIcon
            {
                Glyph = "\uE711",
                FontSize = 9,
                Foreground = _whiteBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        AutomationProperties.SetName(removeButton, "Remove attachment");
        ToolTipService.SetToolTip(removeButton, "Remove image");
        removeButton.Click += (_, _) => RemovePendingAttachment(item);
        tileGrid.Children.Add(removeButton);

        return tileGrid;
    }

    private void RemovePendingAttachment(PendingAttachmentItem item)
    {
        CancelPendingItem(item);
        item.Thumbnail = null;
        _pendingAttachments.Remove(item);
        RebuildPendingAttachmentsStrip();
        UpdateSendButtonEnabled();
    }

    private static void CancelPendingItem(PendingAttachmentItem item)
    {
        CancellationTokenSource? cts = item.Cts;
        item.Cts = null;
        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }
        }
    }

    private void MessagesScrollViewer_ViewChanged(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        double distanceFromBottom = MessagesScrollViewer.ScrollableHeight - MessagesScrollViewer.VerticalOffset;
        _isAtBottom = distanceFromBottom <= AutoScrollThresholdPx;
        if (_isAtBottom)
        {
            _unreadCount = 0;
        }

        UpdateJumpToLatestVisual();
    }

    private void JumpToLatestButton_Click(object sender, RoutedEventArgs e)
    {
        _unreadCount = 0;
        ScrollToBottom(disableAnimation: false);
    }

    private void ComposerTextBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        UpdateSendButtonEnabled();
    }

    private void ComposerTextBox_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == global::Windows.System.VirtualKey.V)
        {
            global::Windows.UI.Core.CoreVirtualKeyStates ctrlState =
                InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Control);
            bool isCtrlDown =
                (ctrlState & global::Windows.UI.Core.CoreVirtualKeyStates.Down) ==
                global::Windows.UI.Core.CoreVirtualKeyStates.Down;
            if (isCtrlDown && _isConnected)
            {
                try
                {
                    global::Windows.ApplicationModel.DataTransfer.DataPackageView content =
                        global::Windows.ApplicationModel.DataTransfer.Clipboard.GetContent();
                    bool hasBitmap = content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.Bitmap);
                    bool hasFiles = content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems)
                        && !content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.Text);
                    if (hasBitmap || hasFiles)
                    {
                        e.Handled = true;
                        _ = TryHandleClipboardPasteAsync(content);
                        return;
                    }
                }
                catch (Exception)
                {
                    // Ignore clipboard errors in restricted sessions.
                }
            }
        }

        if (e.Key != global::Windows.System.VirtualKey.Enter)
        {
            return;
        }

        global::Windows.UI.Core.CoreVirtualKeyStates shiftState =
            InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Shift);
        bool isShiftDown =
            (shiftState & global::Windows.UI.Core.CoreVirtualKeyStates.Down) ==
            global::Windows.UI.Core.CoreVirtualKeyStates.Down;

        if (isShiftDown)
        {
            return;
        }

        e.Handled = true;
        TrySubmitComposer();
    }

    private void SendButton_Click(object sender, RoutedEventArgs e)
    {
        TrySubmitComposer();
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
