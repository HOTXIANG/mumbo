using System.Globalization;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>
/// NeoMumble-aligned per-channel messages pane with channel header, unread/jump-to-latest pill,
/// grouped glass chat bubbles (local right-aligned tinted, remote left-aligned neutral, centered
/// system capsules), empty state, and multiline glass composer (Enter sends, Shift+Enter newline).
/// </summary>
public sealed partial class MessagesPane : UserControl
{
    private const double AutoScrollThresholdPx = 24.0;
    private const double MaxBubbleWidth = 520.0;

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

    private readonly List<ChatMessage> _messages = new();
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
    /// Raised when the user submits a non-empty message via Enter or the Send button.
    /// </summary>
    public event EventHandler<string>? MessageSubmitted;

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

    private void RebuildMessageList()
    {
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

            _lastGroupStack.Children.Add(CreateBubbleBorder(message.Body, isLocal));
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
        groupStack.Children.Add(CreateBubbleBorder(message.Body, isLocal));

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

    private Border CreateBubbleBorder(string body, bool isLocal)
    {
        return new Border
        {
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            MaxWidth = MaxBubbleWidth,
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12, 8, 12, 8),
            Background = isLocal ? _localBubbleBg : _remoteBubbleBg,
            BorderBrush = isLocal ? _localBubbleBorder : _remoteBubbleBorder,
            BorderThickness = new Thickness(1),
            Child = new TextBlock
            {
                Text = body,
                FontSize = 13,
                Foreground = isLocal ? _whiteBrush : _primaryTextBrush,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true,
            },
        };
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
        SendButton.IsEnabled = _isConnected && !string.IsNullOrWhiteSpace(ComposerTextBox.Text);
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

        string trimmed = ComposerTextBox.Text.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            return;
        }

        MessageSubmitted?.Invoke(this, trimmed);
        ClearComposer();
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
