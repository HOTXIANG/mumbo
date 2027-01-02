using System.Globalization;
using System.Text.RegularExpressions;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Controls;
using Mumbo.Windows.MacControls;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;
using WinRT.Interop;

namespace Mumbo.Windows.Views;

/// <summary>Submitted chat message payload with optional uploaded attachment IDs, mentions, and reply target.</summary>
public sealed record MessageSubmitRequest(
    string Body,
    IReadOnlyList<string> AttachmentIds,
    IReadOnlyList<string>? MentionIdentities = null,
    bool MentionAll = false,
    string? ReplyToId = null);

/// <summary>Reaction toggle payload emitted when the user clicks a reaction pill or picks an emoji.</summary>
public sealed record MessageReactionRequest(
    ChatMessage Message,
    string Emoji);

/// <summary>Submitted message edit payload emitted when confirming an edit in the composer.</summary>
public sealed record MessageEditSubmitRequest(
    string MessageId,
    string Body,
    bool IsDirect,
    string? PeerIdentity,
    string? ChannelId,
    IReadOnlyList<string>? MentionIdentities,
    bool? MentionAll);

/// <summary>Gallery presentation request triggered when clicking an inline image/stack or pressing Space.</summary>
public sealed record AttachmentGalleryRequest(
    IReadOnlyList<string> AttachmentIds,
    int InitialIndex,
    global::Windows.Foundation.Rect? OriginBounds = null,
    Control? OriginElement = null,
    bool OriginFillsBounds = false,
    Func<string, QuickLookFrameEntry?>? OriginFrameResolver = null);

/// <summary>User-visible composer feedback payload (never contains raw clipboard file paths or secrets).</summary>
public sealed record ComposerFeedbackEventArgs(
    string Title,
    string Message,
    bool IsWarning = true);

/// <summary>Event args raised when the user clicks a sender header pill to inspect the user profile.</summary>
public sealed record SenderProfileRequestedEventArgs(
    string SenderIdentity,
    string SenderDisplayName,
    FrameworkElement AnchorElement);

/// <summary>
/// Apple-benchmark iMessage chat pane (<c>docs/ui-reference/imessage-chat/</c>) with:
/// grouped bubble radii (18 / 5) and curved Bézier tails (7×11, RTL-mirrored), centered time
/// separators, hover-reveal monospaced timestamps, lightweight delivery captions, entrance
/// motion honoring <c>UISettings.AnimationsEnabled</c>, 3-dot typing indicator capsule
/// (0.45 static opacity under reduced motion), floating circular glass scroll-to-bottom button,
/// fanned <see cref="PhotoStackControl"/> with Space Quick Look handoff, fixed <c>Ctrl+V</c>
/// image paste (including <c>StorageItems</c> + <c>Text</c>), and blank-area focus blur.
/// </summary>
public sealed partial class MessagesPane : UserControl
{
    private const double SystemCaptionMaxWidth = 520.0;
    private const double StickySenderHeaderTopInset = 8.0;
    private const double PendingThumbMaxWidth = 84.0;
    private const double PendingThumbMaxHeight = 58.0;
    private const double PendingThumbMinTapDimension = 44.0;
    private const double PendingThumbCornerRadius = 12.0;
    private const long MaxRawFileBytes = 32L * 1024L * 1024L;

    private static readonly Regex HttpUrlRegex = new(
        @"https?://[^\s<>""']+",
        RegexOptions.Compiled | RegexOptions.CultureInvariant | RegexOptions.IgnoreCase);

    private enum PendingAttachmentState
    {
        Compressing,
        Uploading,
        Ready,
        Failed,
    }

    private sealed class FileSizeLimitExceededException : Exception
    {
        public FileSizeLimitExceededException()
            : base("Image file exceeds local processing size limit.")
        {
        }
    }

    private sealed class PendingAttachmentItem
    {
        public string LocalId { get; } = Guid.NewGuid().ToString("N");
        public required byte[] RawBytes { get; init; }
        public required string FileName { get; init; }
        public required AttachmentUploadTarget Target { get; init; }
        public PendingAttachmentState State { get; set; } = PendingAttachmentState.Compressing;
        public AttachmentResponse? Uploaded { get; set; }
        public BitmapImage? Thumbnail { get; set; }
        public string? ErrorMessage { get; set; }
        public CancellationTokenSource? Cts { get; set; }
    }

    private SolidColorBrush _incomingTextBrush = null!;
    private SolidColorBrush _friendBubbleBg = null!;
    private SolidColorBrush _friendBubbleBorder = null!;
    private SolidColorBrush _pmBubbleBg = null!;
    private SolidColorBrush _pmBubbleBorder = null!;
    private SolidColorBrush _failedBubbleBg = null!;
    private SolidColorBrush _failedBubbleBorder = null!;
    private SolidColorBrush _systemCapsuleBg = null!;
    private SolidColorBrush _systemCapsuleBorder = null!;
    private SolidColorBrush _senderPillBg = null!;
    private SolidColorBrush _stickySenderPillBg = null!;
    private SolidColorBrush _avatarBg = null!;
    private SolidColorBrush _primaryTextBrush = null!;
    private SolidColorBrush _whiteBrush = null!;
    private SolidColorBrush _mutedTextBrush = null!;
    private SolidColorBrush _tertiaryTextBrush = null!;
    private SolidColorBrush _timeSeparatorBrush = null!;
    private SolidColorBrush _deliveredBrush = null!;
    private SolidColorBrush _failedCaptionBrush = null!;
    private SolidColorBrush _linkIncomingBrush = null!;
    private SolidColorBrush _localSenderBrush = null!;
    private SolidColorBrush _attachmentPlaceholderBg = null!;
    private SolidColorBrush _attachmentBorderBrush = null!;
    private SolidColorBrush _composerDisabledButtonBg = null!;
    private SolidColorBrush _composerDisabledButtonBorder = null!;
    private Brush _sendEnabledBg = null!;
    private SolidColorBrush _sendEnabledBorder = null!;
    private SolidColorBrush _failedOverlayBg = null!;
    private SolidColorBrush _removeBadgeBg = null!;
    private SolidColorBrush _uploadingOverlayBg = null!;
    private SolidColorBrush _transparentBrush = null!;
    private FontFamily _monoFontFamily = new("Cascadia Mono, Consolas");
    private bool _isLightTheme;

    private readonly List<ChatMessage> _messages = new();
    private readonly List<PendingAttachmentItem> _pendingAttachments = new();
    private readonly List<PhotoStackControl> _activePhotoStacks = new();
    private readonly AttachmentDimensionCache _attachmentDimensions = new();
    private readonly QuickLookFrameStore _quickLookFrameStore = new();
    private readonly Dictionary<string, (ChatMessageDeliveryState State, string? ErrorReason)> _deliveryOverrides =
        new(StringComparer.Ordinal);
    private readonly List<string> _typingUsers = new();
    private readonly List<TypingParticipant> _typingParticipants = new();
    private string? _typingAvatarSignature;
    private AvatarLoadScope? _typingLoadScope;
    private TypingComposerEmitter? _typingEmitter;
    private readonly HashSet<PhotoStackControl> _focusedPhotoStacks = new();
    private readonly HashSet<PhotoStackControl> _hoveredPhotoStacks = new();
    private readonly HashSet<PhotoStackControl> _draggingPhotoStacks = new();
    private readonly List<TranslateTransform> _swipeTimestampTransforms = new();

    private readonly HashSet<string> _selectedMentionIdentities = new(StringComparer.Ordinal);
    private bool _selectedMentionAll;
    private MentionActiveQuery? _activeMentionQuery;
    private IReadOnlyList<MentionCandidate> _mentionCandidates = [];
    private int _mentionSelectedIndex;
    private string? _directPeerDisplayName;
    private bool _directPeerOnline;
    private string _backToChannelName = string.Empty;
    private SolidColorBrush _mentionBadgeBg = null!;
    private SolidColorBrush _mentionAccentBarBrush = null!;
    private SolidColorBrush _mentionBubbleWashBrush = null!;
    private SolidColorBrush _mentionBubbleBorderBrush = null!;
    private SolidColorBrush _mentionSelfPillFgBrush = null!;
    private SolidColorBrush _mentionUserPillFgBrush = null!;
    private SolidColorBrush _mentionOutgoingPillBgBrush = null!;
    private SolidColorBrush _mentionRowSelectedBgBrush = null!;
    private SolidColorBrush _mentionOnlineDotBrush = null!;
    private SolidColorBrush _mentionAllBadgeFgBrush = null!;

    private Storyboard? _typingStoryboard;
    private string _channelName = string.Empty;
    private string? _localIdentity;
    private bool _isGuestDmRestricted;
    private string? _placeholderOverride;
    private bool _isConnected;
    private bool _isAtBottom = true;
    private int _unreadCount;
    private int _liveStreamCount;
    private bool _isBroadcastingLive;
    private double _timelineSwipeOffsetX;
    private bool? _activeDragSwipeAllowed;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? _hoverTimestampTimer;
    private TextBlock? _pendingHoverTimestamp;
    private bool _sendButtonShown;
    private bool _animationsEnabled = true;
    private bool _isWindowActive = true;
    private bool _isJumpToLatestShown;
    private bool _isUnreadBadgeShown;
    private int _lastUnreadBadgeCount;
    private int _lastStreamsBadgeCount;
    private bool _isTypingIndicatorShown;
    private bool _isPendingStripShown;
    private bool _mentionPopoverVisible;
    private double _programmaticJumpLastDistance;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? _programmaticScrollSettleTimer;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? _composerNoticeTimer;
    private readonly HashSet<string> _animatedPendingTileIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, IReadOnlyList<MessageReactionSummary>> _previousReactionsByMessageId =
        new(StringComparer.Ordinal);
    private int _scrollAnchorGeneration;
    private bool _isScrollingToBottom;
    private int _foldedCount;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? _autoFoldTimer;
    private bool _pendingScrollToBottom;
    private bool _pendingScrollDisableAnimation = true;
    private TextBlock? _latestDeliveryCaptionTextBlock;
    private ChatMessage? _latestDeliveryCaptionMessage;
    private ContentControl? _latestDeliveryReceiptContainer;
    private global::Windows.UI.Color _canvasRingColor;
    private AvatarLoadScope? _readReceiptLoadScope;
    private readonly Dictionary<string, ContentControl> _watermarkContainersByMessageId = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _watermarkSignatureByMessageId = new(StringComparer.Ordinal);
    private readonly Dictionary<string, ChatMessage> _messageById = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Border> _highlightTargetsByMessageId = new(StringComparer.Ordinal);
    private readonly List<RenderedMessageEntry> _renderedEntries = new();
    private UIElement? _activeSelectionTextElement;
    private ChatMessage? _editingMessage;
    private ChatMessage? _replyingMessage;
    private bool _isImeComposing;
    private string? _highlightedMessageId;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? _highlightTimer;
    private SolidColorBrush _editBannerBgBrush = null!;
    private SolidColorBrush _editBannerBorderBrush = null!;
    private SolidColorBrush _editBannerAccentBrush = null!;
    private SolidColorBrush _replyBannerBgBrush = null!;
    private SolidColorBrush _replyBannerBorderBrush = null!;
    private SolidColorBrush _replyBannerAccentBrush = null!;
    private SolidColorBrush _editHighlightBrush = null!;
    private SolidColorBrush _reactionActiveBgBrush = null!;
    private SolidColorBrush _reactionActiveBorderBrush = null!;
    private SolidColorBrush _reactionActiveTextBrush = null!;
    private SolidColorBrush _reactionInactiveBgBrush = null!;
    private SolidColorBrush _reactionInactiveBorderBrush = null!;
    private SolidColorBrush _quoteCardBgBrush = null!;
    private SolidColorBrush _quoteCardBorderBrush = null!;
    private SolidColorBrush _tombstoneBgBrush = null!;
    private SolidColorBrush _tombstoneBorderBrush = null!;
    private SolidColorBrush _destructiveRedBrush = null!;
    private IReadOnlyList<TimelineRowSnapshot> _lastRenderedSnapshots = [];
    private TimelineRenderContext _lastRenderedContext;
    private string? _latestDeliverySignature;
    private string? _inspectedMessageId;
    private Flyout? _openInspectorFlyout;
    private MessageReaderInspectorFlyout? _openInspectorControl;
    private LiquidGlassBrush? _composerFlyoutGlassBrush;
    private LiquidGlassBrush? _jumpToLatestGlassBrush;
    private LiquidGlassBrush? _mentionPopoverGlassBrush;
    private readonly RectangleGeometry _stickySenderHeaderClip = new();
    private string? _activeStickyGroupId;
    private string? _activeStickyHeaderSignature;
    private double _activeStickyRoundedOffsetY = double.NaN;
    private Button? _activeStickyHeaderButton;
    private Button? _hiddenInlineHeaderElement;

    private sealed class RenderedMessageEntry
    {
        public required TimelineRowSnapshot Snapshot { get; set; }
        public List<UIElement> Elements { get; } = new(3);
        public Button? SenderHeaderElement { get; set; }
        public UIElement? RowElement { get; set; }
        public string? GroupId { get; set; }
        public PhotoStackControl? PhotoStack { get; set; }
        public TranslateTransform? SwipeTimestampTransform { get; set; }
        public ContentControl? WatermarkHost { get; set; }
        public ContentControl? ReceiptHost { get; set; }
        public TextBlock? DeliveryCaptionTextBlock { get; set; }
        public Border? HighlightBorder { get; set; }
        public UIElement? TextElement { get; set; }
    }

    /// <summary>Raised when the user submits a non-empty text message (legacy text-only event).</summary>
    public event EventHandler<string>? MessageSubmitted;

    /// <summary>Raised when the user submits a message with text and/or uploaded image attachments.</summary>
    public event EventHandler<MessageSubmitRequest>? MessageWithAttachmentsSubmitted;

    /// <summary>Raised when the user confirms an edit to an existing message.</summary>
    public event EventHandler<MessageEditSubmitRequest>? MessageEditSubmitted;

    /// <summary>Raised when the user toggles an emoji reaction on a text or image message.</summary>
    public event EventHandler<MessageReactionRequest>? MessageReactionToggleRequested;

    /// <summary>Raised when the user chooses Delete from a message or photo context menu.</summary>
    public event EventHandler<ChatMessage>? MessageDeleteRequested;

    /// <summary>Optional callback reporting whether the caller holds <c>manage_messages</c> in the current channel.</summary>
    public Func<bool>? CanManageMessagesProvider { get; set; }

    /// <summary>Raised when the user opens an image card or Photo Stack for Quick Look preview.</summary>
    public event EventHandler<AttachmentGalleryRequest>? AttachmentGalleryRequested;

    /// <summary>Raised when the user clicks Retry on a failed outgoing message caption.</summary>
    public event EventHandler<string>? RetryMessageRequested;

    /// <summary>Raised to surface disconnected / over-limit paste feedback without leaking file paths.</summary>
    public event EventHandler<ComposerFeedbackEventArgs>? FeedbackRequested;

    /// <summary>Raised when keyboard focus enters or leaves an inline image card or Photo Stack.</summary>
    public event EventHandler<bool>? MediaFocusChanged;

    /// <summary>Raised when the user picks Go Live / Live from the composer '+' menu.</summary>
    public event EventHandler? GoLiveRequested;

    /// <summary>Raised when the user picks Streams / Watch Live from the composer '+' menu.</summary>
    public event EventHandler? WatchLiveRequested;

    /// <summary>Raised on Photo Stack hover to prefetch <c>AttachmentVariant.Original</c>.</summary>
    public event EventHandler<string>? PrefetchAttachmentOriginalRequested;

    /// <summary>Raised on message receipt / timeline load to enqueue newest-first eager <c>.original</c> downloads.</summary>
    public event EventHandler<IReadOnlyList<string>>? EagerOriginalDownloadRequested;

    /// <summary>Raised when the user clicks Retry on a failed <c>.original</c> download pill or card.</summary>
    public event EventHandler<string>? RetryAttachmentOriginalRequested;

    /// <summary>Raised when the user activates an <c>Idle</c> image card to re-enqueue its <c>.original</c> download.</summary>
    public event EventHandler<string>? EnqueueAttachmentOriginalRequested;

    /// <summary>Raised when the user picks "Direct Message" from a mention chip or sender header/avatar menu.</summary>
    public event EventHandler<string>? DirectMessageRequested;

    /// <summary>Raised when the user clicks "Sign In" on the Guest DM account-required banner.</summary>
    public event EventHandler? AccountSignInRequested;

    /// <summary>Raised when the user clicks "Back to #&lt;Channel&gt;" inside the dedicated 1:1 DM header.</summary>
    public event EventHandler? BackToChannelRequested;

    /// <summary>Optional callback supplying mentionable users (channel participants, online, recent) for autocomplete.</summary>
    public Func<IReadOnlyList<MentionCandidate>>? MentionCandidatesProvider { get; set; }

    /// <summary>Raised when the user clicks a sender header pill to open the native profile / audio inspector.</summary>
    public event EventHandler<SenderProfileRequestedEventArgs>? SenderProfileRequested;

    /// <summary>Optional callback returning already-cached <c>.original</c> bytes for Copy Image menu actions.</summary>
    public Func<string, byte[]?>? OriginalAttachmentBytesProvider { get; set; }

    /// <summary>Optional callback downloading/caching Live Photo companion video (<c>variant=live_video</c>).</summary>
    public Func<string, CancellationToken, Task<string?>>? LoadLiveVideoFileAsync { get; set; }

    /// <summary>Optional callback computing mute-by-default policy for Live Photo playback.</summary>
    public Func<bool, bool>? ShouldMuteLivePhotoByDefault { get; set; }

    /// <summary>Optional callback returning the server's parsed retention policy for expired-media captions.</summary>
    public Func<RetentionPolicyInfo?>? RetentionPolicyProvider { get; set; }

    /// <summary>Optional callback returning the current <c>.original</c> download state for an attachment ID.</summary>
    public Func<string, OriginalDownloadState>? OriginalDownloadStateProvider { get; set; }

    /// <summary>Optional callback returning the outgoing delivery caption ("Read", "Read by N", or "Delivered").</summary>
    public Func<ChatMessage, string>? ReadReceiptCaptionProvider { get; set; }

    /// <summary>Optional callback returning watermark readers grouped by message ID for the active timeline.</summary>
    public Func<IReadOnlyList<ChatMessage>, IReadOnlyDictionary<string, IReadOnlyList<MessageReader>>>? WatermarkReadersMapProvider { get; set; }

    /// <summary>Optional callback returning all readers covering a specific message (used for outgoing inline summaries).</summary>
    public Func<ChatMessage, IReadOnlyList<MessageReader>>? MessageReadersProvider { get; set; }

    /// <summary>Optional callback returning a live <see cref="ReaderInspectorModel"/> snapshot for a message.</summary>
    public Func<ChatMessage, ReaderInspectorModel>? ReaderInspectorModelProvider { get; set; }

    /// <summary>Optional callback returning the DM peer read receipt for an outgoing DM message.</summary>
    public Func<ChatMessage, PeerReadReceipt?>? DirectPeerReceiptProvider { get; set; }

    /// <summary>Optional callback returning the DM peer display name fallback.</summary>
    public Func<string, string?>? DirectPeerDisplayNameProvider { get; set; }

    /// <summary>Optional callback loading authenticated user avatar bytes (reusing session ETag cache).</summary>
    public Func<string, string?, CancellationToken, Task<byte[]?>>? LoadUserAvatarBytesAsync { get; set; }

    /// <summary>Optional callback emitting outgoing ephemeral typing state for channels or 1:1 DMs.</summary>
    public Func<bool, string?, string?, CancellationToken, Task>? SendTypingAsync { get; set; }

    private string? _activeChannelId;

    /// <summary>Active channel identifier used when emitting channel typing indicators and binding image uploads.</summary>
    public string? ActiveChannelId
    {
        get => _activeChannelId;
        set
        {
            string? normalized = ReadReceiptPolicy.NonEmptyTrimmed(value);
            if (!string.Equals(_activeChannelId, normalized, StringComparison.Ordinal))
            {
                bool hadPrevious = _activeChannelId is not null;
                _activeChannelId = normalized;
                if (hadPrevious && _pendingAttachments.Count > 0)
                {
                    ClearPendingAttachments();
                }
            }
        }
    }

    /// <summary>When <see langword="true"/>, suppresses channel unread sections and renders DM peer receipt rows.</summary>
    public bool IsDirectConversation { get; set; }

    /// <summary>Active DM peer identity when <see cref="IsDirectConversation"/> is <see langword="true"/>.</summary>
    public string? DirectPeerIdentity { get; set; }

    /// <summary>Provides the host window HWND required to initialize <c>FileOpenPicker</c>.</summary>
    public Func<nint>? WindowHandleProvider { get; set; }

    /// <summary>Callback invoked to upload a compressed image payload bound to an explicit conversation target.</summary>
    public Func<byte[], string, string, AttachmentUploadTarget, CancellationToken, Task<AttachmentResponse>>? UploadAttachmentAsync { get; set; }

    /// <summary>Callback invoked to fetch cached or authenticated thumbnail bytes for an attachment ID.</summary>
    public Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? LoadAttachmentBytesAsync { get; set; }

    /// <summary>Optional metadata lookup providing natural image dimensions to avoid layout jump while loading.</summary>
    public Func<string, AttachmentResponse?>? AttachmentMetadataProvider { get; set; }

    /// <summary>Gets or sets the local participant identity used to align and tint outgoing bubbles.</summary>
    public string? LocalIdentity
    {
        get => _localIdentity;
        set => _localIdentity = value;
    }

    /// <summary>Gets whether any inline image card or Photo Stack currently holds keyboard focus.</summary>
    public bool IsMediaFocused => _focusedPhotoStacks.Count > 0;

    public MessagesPane()
    {
        InitializeComponent();
        _animationsEnabled = ReadOsAnimationsEnabled();
        ConfigureLiquidGlassChrome();
        ApplyThemeBrushes();
        ActualThemeChanged += MessagesPane_ActualThemeChanged;
        MessagesListPanel.SizeChanged += MessagesListPanel_SizeChanged;
        MessagesScrollViewer.SizeChanged += MessagesScrollViewer_SizeChanged;
        StickySenderHeaderHost.Clip = _stickySenderHeaderClip;
        UiMotionHelper.AttachPressFeedback(JumpToLatestButton, () => _animationsEnabled);
        UiMotionHelper.AttachPressFeedback(ComposerPlusButton, () => _animationsEnabled);

        UpdateEmptyStateVisuals();
        UpdateComposerState();
        UpdateTypingIndicatorVisual();
    }

    private static bool ReadOsAnimationsEnabled()
    {
        try
        {
            return new global::Windows.UI.ViewManagement.UISettings().AnimationsEnabled;
        }
        catch
        {
            return true;
        }
    }

    private void MessagesPane_ActualThemeChanged(FrameworkElement sender, object args)
    {
        bool nextLight = ActualTheme == ElementTheme.Light;
        if (nextLight == _isLightTheme)
        {
            return;
        }

        ApplyThemeBrushes();
        _typingAvatarSignature = null;
        RebuildMessageList(forceFullReset: true);
        RebuildPendingAttachmentsStrip();
        UpdateSendButtonEnabled();
        UpdateTypingIndicatorVisual();
    }

    private void ApplyThemeBrushes()
    {
        _isLightTheme = ActualTheme == ElementTheme.Light;

        // Outgoing NeoMumble vibrant blue gradient (#148AFF -> #0570F5) with 0.75px white @ 0.26 specular rim.
        _sendEnabledBg = CreateVibrantBlueGradientBrush();
        _sendEnabledBorder = BrushFromArgb(0x42, 0xFF, 0xFF, 0xFF);

        if (_isLightTheme)
        {
            _incomingTextBrush = BrushFromArgb(0xFF, 0x49, 0x49, 0x49);
            _friendBubbleBg = BrushFromArgb(0x24, 0xFF, 0x2D, 0x55);
            _friendBubbleBorder = BrushFromArgb(0x5C, 0xFF, 0x2D, 0x55);
            _pmBubbleBg = BrushFromArgb(0x24, 0xAF, 0x52, 0xDE);
            _pmBubbleBorder = BrushFromArgb(0x6B, 0xAF, 0x52, 0xDE);
            _failedBubbleBg = BrushFromArgb(0x24, 0xFF, 0x3B, 0x30);
            _failedBubbleBorder = BrushFromArgb(0x7A, 0xFF, 0x3B, 0x30);
            _systemCapsuleBg = BrushFromArgb(0xE0, 0xF2, 0xF2, 0xF7);
            _systemCapsuleBorder = BrushFromArgb(0x14, 0x00, 0x00, 0x00);
            _senderPillBg = BrushFromArgb(0xFF, 0xF8, 0xF8, 0xF8);
            _stickySenderPillBg = BrushFromArgb(0xB8, 0xFF, 0xFF, 0xFF); // white @ 0.72 per sticky-sender-headers §5
            _avatarBg = BrushFromArgb(0xFF, 0xD0, 0xD0, 0xD0);
            _primaryTextBrush = BrushFromArgb(0xFF, 0x1C, 0x1C, 0x1E);
            _mutedTextBrush = BrushFromArgb(0x99, 0x3C, 0x3C, 0x43);
            _tertiaryTextBrush = BrushFromArgb(0x66, 0x3C, 0x3C, 0x43);
            _timeSeparatorBrush = BrushFromArgb(0xB8, 0x3C, 0x3C, 0x43);
            _deliveredBrush = BrushFromArgb(0xB8, 0x3C, 0x3C, 0x43);
            _failedCaptionBrush = BrushFromArgb(0xFF, 0xD7, 0x00, 0x15);
            _linkIncomingBrush = BrushFromArgb(0xFF, 0x00, 0x62, 0xCC);
            var lightSelf = MumboAccentPalette.GetSelfAccent(isLightTheme: true);
            _localSenderBrush = BrushFromArgb(0xFF, lightSelf.R, lightSelf.G, lightSelf.B);
            _attachmentPlaceholderBg = BrushFromArgb(0xE0, 0xF2, 0xF2, 0xF7);
            _attachmentBorderBrush = BrushFromArgb(0x1A, 0x00, 0x00, 0x00);
            _composerDisabledButtonBg = BrushFromArgb(0xE8, 0xEF, 0xEF, 0xF4);
            _composerDisabledButtonBorder = BrushFromArgb(0x1A, 0x00, 0x00, 0x00);
            ComposerFadeStopTop.Color = global::Windows.UI.Color.FromArgb(0x00, 0xFF, 0xFF, 0xFF);
            ComposerFadeStopMid.Color = global::Windows.UI.Color.FromArgb(0xBF, 0xFF, 0xFF, 0xFF);
            ComposerFadeStopBottom.Color = global::Windows.UI.Color.FromArgb(0xF2, 0xFF, 0xFF, 0xFF);
            _canvasRingColor = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF);
        }
        else
        {
            _incomingTextBrush = BrushFromArgb(0xFF, 0xEC, 0xEC, 0xEC);
            _friendBubbleBg = BrushFromArgb(0x36, 0xFF, 0x37, 0x5F);
            _friendBubbleBorder = BrushFromArgb(0x5C, 0xFF, 0x37, 0x5F);
            _pmBubbleBg = BrushFromArgb(0x36, 0xBF, 0x5A, 0xF2);
            _pmBubbleBorder = BrushFromArgb(0x6B, 0xBF, 0x5A, 0xF2);
            _failedBubbleBg = BrushFromArgb(0x36, 0xFF, 0x45, 0x3A);
            _failedBubbleBorder = BrushFromArgb(0x7A, 0xFF, 0x45, 0x3A);
            _systemCapsuleBg = BrushFromArgb(0xB3, 0x2C, 0x2C, 0x30);
            _systemCapsuleBorder = BrushFromArgb(0x1F, 0xFF, 0xFF, 0xFF);
            _senderPillBg = BrushFromArgb(0xFF, 0x3B, 0x3B, 0x3B);
            _stickySenderPillBg = BrushFromArgb(0xC7, 0x36, 0x36, 0x3A); // #36363A @ 0.78 per sticky-sender-headers §5
            _avatarBg = BrushFromArgb(0xFF, 0x61, 0x61, 0x61);
            _primaryTextBrush = BrushFromArgb(0xFF, 0xF5, 0xF5, 0xF7);
            _mutedTextBrush = BrushFromArgb(0xB3, 0xEB, 0xEB, 0xF5);
            _tertiaryTextBrush = BrushFromArgb(0x80, 0xEB, 0xEB, 0xF5);
            _timeSeparatorBrush = BrushFromArgb(0xFF, 0xA1, 0xA1, 0xAA);
            _deliveredBrush = BrushFromArgb(0xB3, 0xEB, 0xEB, 0xF5);
            _failedCaptionBrush = BrushFromArgb(0xFF, 0xFF, 0x69, 0x61);
            _linkIncomingBrush = BrushFromArgb(0xFF, 0x64, 0xD2, 0xFF);
            var darkSelf = MumboAccentPalette.GetSelfAccent(isLightTheme: false);
            _localSenderBrush = BrushFromArgb(0xFF, darkSelf.R, darkSelf.G, darkSelf.B);
            _attachmentPlaceholderBg = BrushFromArgb(0x66, 0x2C, 0x2C, 0x30);
            _attachmentBorderBrush = BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF);
            _composerDisabledButtonBg = BrushFromArgb(0xCC, 0x2C, 0x2C, 0x30);
            _composerDisabledButtonBorder = BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF);
            ComposerFadeStopTop.Color = global::Windows.UI.Color.FromArgb(0x00, 0x1E, 0x1E, 0x1E);
            ComposerFadeStopMid.Color = global::Windows.UI.Color.FromArgb(0xBF, 0x1E, 0x1E, 0x1E);
            ComposerFadeStopBottom.Color = global::Windows.UI.Color.FromArgb(0xF2, 0x1E, 0x1E, 0x1E);
            _canvasRingColor = global::Windows.UI.Color.FromArgb(0xFF, 0x1E, 0x1E, 0x1E);
        }

        _whiteBrush = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF);
        _failedOverlayBg = BrushFromArgb(0xB8, 0xFF, 0x45, 0x3A);
        _removeBadgeBg = BrushFromArgb(0xCC, 0x00, 0x00, 0x00);
        _uploadingOverlayBg = BrushFromArgb(0x80, 0x00, 0x00, 0x00);
        _transparentBrush = BrushFromArgb(0x00, 0x00, 0x00, 0x00);

        _mentionBadgeBg = BrushFromArgb(
            MentionUiTokens.BadgeFill.A, MentionUiTokens.BadgeFill.R, MentionUiTokens.BadgeFill.G, MentionUiTokens.BadgeFill.B);
        _mentionOutgoingPillBgBrush = BrushFromArgb(
            MentionUiTokens.OutgoingPillBg.A, MentionUiTokens.OutgoingPillBg.R, MentionUiTokens.OutgoingPillBg.G, MentionUiTokens.OutgoingPillBg.B);
        _mentionOnlineDotBrush = BrushFromArgb(0xFF, 0x30, 0xD1, 0x58);
        _mentionAllBadgeFgBrush = _whiteBrush;

        if (_isLightTheme)
        {
            _mentionAccentBarBrush = BrushFromArgb(
                MentionUiTokens.AccentBarLight.A, MentionUiTokens.AccentBarLight.R, MentionUiTokens.AccentBarLight.G, MentionUiTokens.AccentBarLight.B);
            _mentionBubbleWashBrush = BrushFromArgb(
                MentionUiTokens.BubbleWashLight.A, MentionUiTokens.BubbleWashLight.R, MentionUiTokens.BubbleWashLight.G, MentionUiTokens.BubbleWashLight.B);
            _mentionBubbleBorderBrush = BrushFromArgb(
                MentionUiTokens.BubbleBorderLight.A, MentionUiTokens.BubbleBorderLight.R, MentionUiTokens.BubbleBorderLight.G, MentionUiTokens.BubbleBorderLight.B);
            _mentionSelfPillFgBrush = BrushFromArgb(
                MentionUiTokens.SelfPillTextLight.A, MentionUiTokens.SelfPillTextLight.R, MentionUiTokens.SelfPillTextLight.G, MentionUiTokens.SelfPillTextLight.B);
            _mentionUserPillFgBrush = BrushFromArgb(
                MentionUiTokens.UserPillTextLight.A, MentionUiTokens.UserPillTextLight.R, MentionUiTokens.UserPillTextLight.G, MentionUiTokens.UserPillTextLight.B);
            _mentionRowSelectedBgBrush = BrushFromArgb(0x24, 0x00, 0x7A, 0xFF);
        }
        else
        {
            _mentionAccentBarBrush = BrushFromArgb(
                MentionUiTokens.AccentBarDark.A, MentionUiTokens.AccentBarDark.R, MentionUiTokens.AccentBarDark.G, MentionUiTokens.AccentBarDark.B);
            _mentionBubbleWashBrush = BrushFromArgb(
                MentionUiTokens.BubbleWashDark.A, MentionUiTokens.BubbleWashDark.R, MentionUiTokens.BubbleWashDark.G, MentionUiTokens.BubbleWashDark.B);
            _mentionBubbleBorderBrush = BrushFromArgb(
                MentionUiTokens.BubbleBorderDark.A, MentionUiTokens.BubbleBorderDark.R, MentionUiTokens.BubbleBorderDark.G, MentionUiTokens.BubbleBorderDark.B);
            _mentionSelfPillFgBrush = BrushFromArgb(
                MentionUiTokens.SelfPillTextDark.A, MentionUiTokens.SelfPillTextDark.R, MentionUiTokens.SelfPillTextDark.G, MentionUiTokens.SelfPillTextDark.B);
            _mentionUserPillFgBrush = BrushFromArgb(
                MentionUiTokens.UserPillTextDark.A, MentionUiTokens.UserPillTextDark.R, MentionUiTokens.UserPillTextDark.G, MentionUiTokens.UserPillTextDark.B);
            _mentionRowSelectedBgBrush = BrushFromArgb(0x47, 0x0A, 0x84, 0xFF);
        }

        // Static Tier 3 Edit Banner tokens matching focused macOS #942 / message-actions/README.md (zero live blur shaders).
        global::Windows.UI.Color editAccent = NeoMumbleThemeHelper.GetEditAccentColor(
            _isLightTheme ? ElementTheme.Light : ElementTheme.Dark);
        _editBannerAccentBrush = NeoMumbleThemeHelper.CreateBrush(editAccent);
        _editHighlightBrush = NeoMumbleThemeHelper.CreateBrush(editAccent);
        _editBannerBgBrush = _isLightTheme
            ? BrushFromArgb(0xFF, 0xEF, 0xEF, 0xEF)
            : BrushFromArgb(0xFF, 0x33, 0x33, 0x33);
        _editBannerBorderBrush = _isLightTheme
            ? BrushFromArgb(0x1F, 0x00, 0x00, 0x00)
            : BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF);
        EditBannerBorder.Background = _editBannerBgBrush;
        EditBannerBorder.BorderBrush = _editBannerBorderBrush;
        EditBannerAccentBar.Background = _editBannerAccentBrush;
        // #9A4D00 on #EFEFEF achieves 5.32:1 WCAG AA in Light; #EC9A46 on #333333 achieves 5.58:1 in Dark.
        EditBannerTitleText.Foreground = _isLightTheme
            ? BrushFromArgb(0xFF, 0x9A, 0x4D, 0x00)
            : _editBannerAccentBrush;
        EditBannerPreviewText.Foreground = _mutedTextBrush;
        EditBannerTitleText.Text = LocalizeUi("Editing message", "正在编辑消息");
        string cancelEditLabel = LocalizeUi("Cancel edit", "取消编辑");
        AutomationProperties.SetName(EditBannerCancelButton, cancelEditLabel);
        ToolTipService.SetToolTip(EditBannerCancelButton, cancelEditLabel);

        // Static Tier 3 Reply Banner, Quote Card, Reaction Pills & Tombstone tokens (message-actions/README.md §2, zero per-row shaders).
        ElementTheme activeTheme = _isLightTheme ? ElementTheme.Light : ElementTheme.Dark;
        global::Windows.UI.Color replyAccent = NeoMumbleThemeHelper.GetReplyAccentColor(activeTheme);
        _replyBannerAccentBrush = NeoMumbleThemeHelper.CreateBrush(replyAccent);
        _replyBannerBgBrush = _isLightTheme
            ? BrushFromArgb(0xFF, 0xEF, 0xEF, 0xEF)
            : BrushFromArgb(0xFF, 0x33, 0x33, 0x33);
        _replyBannerBorderBrush = _editBannerBorderBrush;
        ReplyBannerBorder.Background = _replyBannerBgBrush;
        ReplyBannerBorder.BorderBrush = _replyBannerBorderBrush;
        ReplyBannerAccentBar.Background = _replyBannerAccentBrush;
        ReplyBannerTitleText.Foreground = _replyBannerAccentBrush;
        ReplyBannerPreviewText.Foreground = _mutedTextBrush;
        string cancelReplyLabel = LocalizeUi("Cancel reply", "取消回复");
        AutomationProperties.SetName(ReplyBannerCancelButton, cancelReplyLabel);
        ToolTipService.SetToolTip(ReplyBannerCancelButton, cancelReplyLabel);

        var selfAccent = MumboAccentPalette.GetSelfAccent(_isLightTheme);
        _reactionActiveTextBrush = BrushFromArgb(0xFF, selfAccent.R, selfAccent.G, selfAccent.B);
        _reactionActiveBgBrush = _isLightTheme
            ? BrushFromArgb(0x24, selfAccent.R, selfAccent.G, selfAccent.B)   // ~0.14
            : BrushFromArgb(0x38, selfAccent.R, selfAccent.G, selfAccent.B);  // ~0.22
        _reactionActiveBorderBrush = _isLightTheme
            ? BrushFromArgb(0x85, selfAccent.R, selfAccent.G, selfAccent.B)   // ~0.52
            : BrushFromArgb(0x94, selfAccent.R, selfAccent.G, selfAccent.B);  // ~0.58
        _reactionInactiveBgBrush = _isLightTheme
            ? BrushFromArgb(0x0E, 0x00, 0x00, 0x00)   // ~0.055
            : BrushFromArgb(0x17, 0xFF, 0xFF, 0xFF);  // ~0.09
        _reactionInactiveBorderBrush = _isLightTheme
            ? BrushFromArgb(0x17, 0x00, 0x00, 0x00)   // ~0.09
            : BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF);  // ~0.14
        _quoteCardBgBrush = _isLightTheme
            ? BrushFromArgb(0x0C, 0x00, 0x00, 0x00)   // ~0.045
            : BrushFromArgb(0x0F, 0xFF, 0xFF, 0xFF);  // ~0.06
        _quoteCardBorderBrush = _isLightTheme
            ? BrushFromArgb(0x14, 0x00, 0x00, 0x00)   // ~0.08
            : BrushFromArgb(0x1C, 0xFF, 0xFF, 0xFF);  // ~0.11
        _tombstoneBgBrush = _isLightTheme
            ? BrushFromArgb(0x0A, 0x00, 0x00, 0x00)   // ~0.04
            : BrushFromArgb(0x0E, 0xFF, 0xFF, 0xFF);  // ~0.055
        _tombstoneBorderBrush = _isLightTheme
            ? BrushFromArgb(0x17, 0x00, 0x00, 0x00)   // ~0.09
            : BrushFromArgb(0x1F, 0xFF, 0xFF, 0xFF);  // ~0.12
        _destructiveRedBrush = _isLightTheme
            ? BrushFromArgb(0xFF, 0xD7, 0x00, 0x15)
            : BrushFromArgb(0xFF, 0xFF, 0x69, 0x61);

        ApplyLiquidGlassChromeTheme();
    }

    private void ConfigureLiquidGlassChrome()
    {
        ElementTheme theme = ActualTheme;
        G2CornerClipHelper.ApplyContinuousCornerClip(ComposerFieldBorder, ComposerLayoutHelper.FieldCornerRadius);

        _composerFlyoutGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay, theme, _animationsEnabled, _isWindowActive);

        _jumpToLatestGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay, theme, _animationsEnabled, _isWindowActive);
        JumpToLatestButton.Background = _jumpToLatestGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(JumpToLatestButton, 18.0);
        G2CornerClipHelper.ApplyContinuousCornerClip(UnreadCountBadge, 9.0);

        _mentionPopoverGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay, theme, _animationsEnabled, _isWindowActive);
        MentionAutocompleteBorder.Background = _mentionPopoverGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(MentionAutocompleteBorder, 14.0);
    }

    private void ApplyLiquidGlassChromeTheme()
    {
        ElementTheme theme = _isLightTheme ? ElementTheme.Light : ElementTheme.Dark;
        double chromeOpacity = _isWindowActive ? 1.0 : LiquidGlassMaterialPolicy.InactiveChromeOpacity;

        if (_composerFlyoutGlassBrush is not null)
        {
            _composerFlyoutGlassBrush.SetTheme(theme);
            _composerFlyoutGlassBrush.SetAnimationsEnabled(_animationsEnabled);
            _composerFlyoutGlassBrush.SetWindowActive(_isWindowActive);
            var flyoutStyle = new Style(typeof(MenuFlyoutPresenter));
            flyoutStyle.Setters.Add(new Setter(Control.BackgroundProperty, _composerFlyoutGlassBrush));
            flyoutStyle.Setters.Add(new Setter(
                Control.BorderBrushProperty,
                NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                    LiquidGlassSurfaceRole.OnDemandOverlay, theme, _composerFlyoutGlassBrush.ActiveTier, _isWindowActive)));
            flyoutStyle.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(1)));
            flyoutStyle.Setters.Add(new Setter(Control.CornerRadiusProperty, new CornerRadius(12)));
            ComposerPlusFlyout.MenuFlyoutPresenterStyle = flyoutStyle;
        }

        if (_jumpToLatestGlassBrush is not null)
        {
            _jumpToLatestGlassBrush.SetTheme(theme);
            _jumpToLatestGlassBrush.SetAnimationsEnabled(_animationsEnabled);
            _jumpToLatestGlassBrush.SetWindowActive(_isWindowActive);
            JumpToLatestButton.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.OnDemandOverlay, theme, _jumpToLatestGlassBrush.ActiveTier, _isWindowActive);
            JumpToLatestButton.Opacity = chromeOpacity;
        }

        if (_mentionPopoverGlassBrush is not null)
        {
            _mentionPopoverGlassBrush.SetTheme(theme);
            _mentionPopoverGlassBrush.SetAnimationsEnabled(_animationsEnabled);
            _mentionPopoverGlassBrush.SetWindowActive(_isWindowActive);
            MentionAutocompleteBorder.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.OnDemandOverlay, theme, _mentionPopoverGlassBrush.ActiveTier, _isWindowActive);
            if (_mentionPopoverVisible)
            {
                MentionAutocompleteBorder.Opacity = chromeOpacity;
            }
        }
    }

    /// <summary>Updates active vs. inactive window chrome state for floating composer/overlay glass.</summary>
    public void SetWindowActive(bool isWindowActive)
    {
        if (_isWindowActive == isWindowActive)
        {
            return;
        }

        _isWindowActive = isWindowActive;
        ApplyLiquidGlassChromeTheme();
    }

    private static LinearGradientBrush CreateVibrantBlueGradientBrush()
    {
        var brush = new LinearGradientBrush
        {
            StartPoint = new global::Windows.Foundation.Point(0, 0),
            EndPoint = new global::Windows.Foundation.Point(0, 1),
        };
        brush.GradientStops.Add(new GradientStop
        {
            Color = global::Windows.UI.Color.FromArgb(0xFF, 0x14, 0x8A, 0xFF),
            Offset = 0.0,
        });
        brush.GradientStops.Add(new GradientStop
        {
            Color = global::Windows.UI.Color.FromArgb(0xFF, 0x05, 0x70, 0xF5),
            Offset = 1.0,
        });
        return brush;
    }

    private static (double Width, double Height) ComputeFittedImageSize(
        double sourceWidth,
        double sourceHeight,
        double maxWidth,
        double maxHeight)
    {
        if (!double.IsFinite(sourceWidth) || sourceWidth <= 0.0
            || !double.IsFinite(sourceHeight) || sourceHeight <= 0.0)
        {
            return (Math.Min(maxWidth, 160.0), Math.Min(maxHeight, 120.0));
        }

        double scale = Math.Min(1.0, Math.Min(maxWidth / sourceWidth, maxHeight / sourceHeight));
        return (Math.Max(1.0, Math.Round(sourceWidth * scale)), Math.Max(1.0, Math.Round(sourceHeight * scale)));
    }

    /// <summary>Updates the OS animation preference (<c>UISettings.AnimationsEnabled</c>).</summary>
    public void SetAnimationsEnabled(bool animationsEnabled)
    {
        if (_animationsEnabled == animationsEnabled)
        {
            return;
        }

        _animationsEnabled = animationsEnabled;
        ApplyLiquidGlassChromeTheme();
        foreach (PhotoStackControl stack in _activePhotoStacks)
        {
            stack.SetAnimationsEnabled(animationsEnabled);
        }

        UpdateTypingIndicatorVisual();
    }

    /// <summary>Updates active typing users to display the 3-dot iMessage typing indicator capsule (legacy name-only API).</summary>
    public void SetTypingUsers(IReadOnlyList<string>? displayNames)
    {
        _typingParticipants.Clear();
        _typingUsers.Clear();
        if (displayNames is not null)
        {
            foreach (string name in displayNames)
            {
                if (!string.IsNullOrWhiteSpace(name))
                {
                    _typingUsers.Add(name.Trim());
                }
            }
        }

        UpdateTypingIndicatorVisual();
    }

    /// <summary>Updates active rich typing participants (mini-avatars, 3-dot wave, and localized caption).</summary>
    public void SetTypingParticipants(IReadOnlyList<TypingParticipant>? participants)
    {
        _typingParticipants.Clear();
        _typingUsers.Clear();
        if (participants is not null)
        {
            foreach (TypingParticipant p in participants)
            {
                if (!string.IsNullOrWhiteSpace(p.Identity))
                {
                    _typingParticipants.Add(p);
                }
            }
        }

        UpdateTypingIndicatorVisual();
    }

    /// <summary>Sets an optional delivery status override for an outgoing message.</summary>
    public void SetMessageDeliveryState(string messageId, ChatMessageDeliveryState state, string? errorReason = null)
    {
        if (string.IsNullOrWhiteSpace(messageId))
        {
            return;
        }

        if (state == ChatMessageDeliveryState.Sent)
        {
            _deliveryOverrides.Remove(messageId);
        }
        else
        {
            _deliveryOverrides[messageId] = (state, errorReason);
        }

        SyncMessageListIncremental(animateLastMessage: false);
    }

    /// <summary>Updates the active channel name for empty-state and composer placeholder text (header bar removed in v2).</summary>
    public void SetHeader(string channelName, string? topic = null)
    {
        _ = topic;
        _channelName = string.IsNullOrWhiteSpace(channelName) ? string.Empty : channelName.Trim();
        UpdateDirectModeChrome();
        UpdateEmptyStateVisuals();
        UpdateComposerState();
    }

    /// <summary>Configures dedicated 1:1 Direct Message mode header, back capsule, and privacy footer.</summary>
    public void SetDirectConversationHeader(
        bool isDirect,
        string? peerIdentity = null,
        string? peerDisplayName = null,
        bool isOnline = false,
        string? backChannelName = null)
    {
        bool prevIsDirect = IsDirectConversation;
        string? prevPeer = DirectPeerIdentity;
        IsDirectConversation = isDirect;
        DirectPeerIdentity = isDirect ? ReadReceiptPolicy.NonEmptyTrimmed(peerIdentity) : null;
        if (prevIsDirect != IsDirectConversation || !string.Equals(prevPeer, DirectPeerIdentity, StringComparison.Ordinal))
        {
            ClearPendingAttachments();
        }
        _directPeerDisplayName = isDirect
            ? (ReadReceiptPolicy.NonEmptyTrimmed(peerDisplayName) ?? DirectPeerIdentity ?? string.Empty)
            : null;
        _directPeerOnline = isDirect && isOnline;
        _backToChannelName = string.IsNullOrWhiteSpace(backChannelName) ? "channel" : backChannelName.Trim();
        if (isDirect)
        {
            _selectedMentionAll = false;
            DismissMentionAutocomplete();
        }

        UpdateDirectModeChrome();
        UpdateEmptyStateVisuals();
        UpdateComposerState();
    }

    /// <summary>Shows or hides the static Guest DM account-required banner above the composer.</summary>
    public void SetGuestDirectMessageRestricted(bool restricted)
    {
        if (_isGuestDmRestricted == restricted)
        {
            UpdateGuestDmBanner();
            return;
        }

        _isGuestDmRestricted = restricted;
        UpdateGuestDmBanner();
    }

    private void UpdateGuestDmBanner()
    {
        bool show = IsDirectConversation && _isGuestDmRestricted;
        if (!show)
        {
            UiMotionHelper.AnimateVisibility(
                GuestDmBannerBorder,
                visible: false,
                UiMotionTokenKind.BannerSlide,
                _animationsEnabled,
                edge: BannerSlideEdge.Bottom);
            return;
        }

        bool isLight = ActualTheme == ElementTheme.Light;
        global::Windows.UI.Color accent = isLight
            ? global::Windows.UI.Color.FromArgb(0xFF, 0x1D, 0x4E, 0xD8)  // #1D4ED8
            : global::Windows.UI.Color.FromArgb(0xFF, 0x93, 0xC5, 0xFD); // #93C5FD
        byte fillAlpha = isLight ? (byte)0x14 : (byte)0x24;              // 0.08 / 0.14
        byte borderAlpha = isLight ? (byte)0x3D : (byte)0x57;            // 0.24 / 0.34
        GuestDmBannerBorder.Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(fillAlpha, accent.R, accent.G, accent.B));
        GuestDmBannerBorder.BorderBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(borderAlpha, accent.R, accent.G, accent.B));
        GuestDmBannerIcon.Foreground = new SolidColorBrush(accent);
        string message = AccountAuthLocalization.Get("AuthGuestDmBanner");
        string cta = AccountAuthLocalization.Get("AuthSignIn");
        GuestDmBannerText.Text = message;
        GuestDmBannerSignInButton.Content = cta;
        AutomationProperties.SetName(GuestDmBannerSignInButton, cta);
        AutomationProperties.SetName(GuestDmBannerBorder, message);
        UiMotionHelper.AnimateVisibility(
            GuestDmBannerBorder,
            visible: true,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom);
    }

    /// <summary>Displays a transient inline notice pill above the composer (upload/quote/action feedback).</summary>
    public void ShowComposerNotice(string message, bool isWarning = false)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            DismissComposerNotice();
            return;
        }

        ComposerNoticeText.Text = message.Trim();
        ComposerNoticeIcon.Glyph = isWarning ? "\uE7BA" : "\uE946";
        ComposerNoticeIcon.Foreground = isWarning ? _editBannerAccentBrush : _replyBannerAccentBrush;
        AutomationProperties.SetName(ComposerNoticeBorder, ComposerNoticeText.Text);
        UiMotionHelper.AnimateVisibility(
            ComposerNoticeBorder,
            visible: true,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom);

        if (_composerNoticeTimer is null && DispatcherQueue is not null)
        {
            _composerNoticeTimer = DispatcherQueue.CreateTimer();
            _composerNoticeTimer.IsRepeating = false;
            _composerNoticeTimer.Tick += ComposerNoticeTimer_Tick;
        }

        if (_composerNoticeTimer is not null)
        {
            _composerNoticeTimer.Stop();
            _composerNoticeTimer.Interval = TimeSpan.FromSeconds(4);
            _composerNoticeTimer.Start();
        }
    }

    private void DismissComposerNotice()
    {
        _composerNoticeTimer?.Stop();
        UiMotionHelper.AnimateVisibility(
            ComposerNoticeBorder,
            visible: false,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom);
    }

    private void ComposerNoticeTimer_Tick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args) =>
        DismissComposerNotice();

    private void ComposerNoticeDismissButton_Click(object sender, RoutedEventArgs e) =>
        DismissComposerNotice();

    private void GuestDmBannerSignInButton_Click(object sender, RoutedEventArgs e)
    {
        AccountSignInRequested?.Invoke(this, EventArgs.Empty);
    }

    private void UpdateDirectModeChrome()
    {
        if (!IsDirectConversation || string.IsNullOrEmpty(DirectPeerIdentity))
        {
            DirectMessageHeaderBorder.Visibility = Visibility.Collapsed;
            DirectPrivacyFooter.Visibility = Visibility.Collapsed;
            UpdateGuestDmBanner();
            return;
        }

        string name = DirectMessageDisplayHelper.ResolveTitle(_directPeerDisplayName, username: null, DirectPeerIdentity);
        (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(DirectPeerIdentity);
        DirectHeaderAvatarBorder.Background = BrushFromArgb(0xFF, r, g, b);
        DirectHeaderAvatarInitial.Text = AvatarFallbackStyle.GetInitialCharacter(name, DirectPeerIdentity);
        DirectHeaderPresenceDot.Fill = _directPeerOnline
            ? BrushFromArgb(0xFF, 0x30, 0xD1, 0x58)
            : BrushFromArgb(0xFF, 0x8E, 0x8E, 0x93);
        DirectHeaderNameText.Text = name;
        DirectHeaderSubtitleText.Text = DirectMessageDisplayHelper.ResolveSubtitle(username: null, DirectPeerIdentity, _directPeerOnline);
        BackToChannelLabel.Text = $"Back to #{_backToChannelName}";
        AutomationProperties.SetName(BackToChannelButton, $"Back to #{_backToChannelName}");
        DirectPrivacyFooterText.Text = $"Direct messages are private between you and {name}. @all is disabled.";
        DirectMessageHeaderBorder.Visibility = Visibility.Visible;
        DirectPrivacyFooter.Visibility = Visibility.Visible;
        UpdateGuestDmBanner();
    }

    private void BackToChannelButton_Click(object sender, RoutedEventArgs e)
    {
        DismissMentionAutocomplete();
        BackToChannelRequested?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Updates the composer '+' menu live stream state and badge count.</summary>
    public void SetLiveStreamState(int streamCount, bool isBroadcasting)
    {
        _liveStreamCount = Math.Max(0, streamCount);
        _isBroadcastingLive = isBroadcasting;

        PlusGoLiveMenuItem.Text = isBroadcasting ? "Live" : "Go Live…";
        PlusGoLiveIcon.Foreground = isBroadcasting
            ? BrushFromArgb(0xFF, 0xEB, 0x38, 0x45)
            : _primaryTextBrush;

        PlusStreamsMenuItem.Text = _liveStreamCount > 0
            ? string.Create(CultureInfo.InvariantCulture, $"Streams ({_liveStreamCount})")
            : "Streams";

        if (_liveStreamCount > 0)
        {
            PlusStreamsBadgeText.Text = UnreadBadgeFormatter.FormatBadgeText(_liveStreamCount);
            bool wasShown = PlusStreamsBadge.Visibility == Visibility.Visible;
            UiMotionHelper.AnimateVisibility(
                PlusStreamsBadge,
                visible: true,
                UiMotionTokenKind.BadgePop,
                _animationsEnabled,
                initialScale: 0.72,
                renderTransformOrigin: new global::Windows.Foundation.Point(0.5, 0.5));
            if (wasShown && _liveStreamCount != _lastStreamsBadgeCount)
            {
                UiMotionHelper.PlayBadgePop(PlusStreamsBadge, _animationsEnabled, fromScale: 0.84);
            }
        }
        else
        {
            UiMotionHelper.AnimateVisibility(
                PlusStreamsBadge,
                visible: false,
                UiMotionTokenKind.BadgePop,
                _animationsEnabled,
                initialScale: 0.72,
                renderTransformOrigin: new global::Windows.Foundation.Point(0.5, 0.5));
        }

        _lastStreamsBadgeCount = _liveStreamCount;
    }

    /// <summary>Replaces the displayed message history and scrolls to the latest message.</summary>
    public void SetMessages(IEnumerable<ChatMessage>? messages, string? localIdentity = null)
    {
        if (localIdentity is not null)
        {
            _localIdentity = localIdentity;
        }

        string? firstRenderedId = _foldedCount < _messages.Count ? _messages[_foldedCount].Id : null;
        _messages.Clear();
        if (messages is not null)
        {
            _messages.AddRange(messages);
        }

        _foldedCount = TimelineScrollPolicy.PreserveFoldedCount(_messages, firstRenderedId);
        _unreadCount = 0;
        _isAtBottom = true;
        CancelPendingHoverTimestamp();
        SyncMessageListIncremental(animateLastMessage: false);
        UpdateEmptyStateVisuals();
        UpdateShowEarlierVisual();
        RestartAutoFoldTimer();

        if (_messages.Count > 0)
        {
            ScrollToBottomInitial();
            UpdateJumpToLatestVisual();
            if (_isConnected)
            {
                RaiseEagerOriginalDownloadsNewestFirst(_messages);
            }
        }
        else
        {
            UpdateJumpToLatestVisual();
            MessagesEdgeOverlay.HasContent = false;
            MessagesListPanel.Opacity = 1.0;
        }
    }

    /// <summary>Appends a single message with iMessage spring entrance animation.</summary>
    public void AppendMessage(ChatMessage message, string? localIdentity = null)
    {
        ArgumentNullException.ThrowIfNull(message);

        if (localIdentity is not null)
        {
            _localIdentity = localIdentity;
        }

        _messages.Add(message);
        // Incremental diff appends only the new tail message and rebuilds affected neighbor(s) only.
        SyncMessageListIncremental(animateLastMessage: true);
        UpdateEmptyStateVisuals();

        if (_isConnected && message.AttachmentIds is { Count: > 0 })
        {
            RaiseEagerOriginalDownloadsNewestFirst([message]);
        }

        bool isLocal = IsLocalMessage(message);
        if (_isAtBottom || isLocal)
        {
            _unreadCount = 0;
            ScrollToBottom(disableAnimation: !_animationsEnabled);
        }
        else
        {
            _unreadCount++;
        }

        UpdateJumpToLatestVisual();
        RestartAutoFoldTimer();
    }

    /// <summary>Enables or disables the message composer based on channel/server connection state.</summary>
    public void SetConnected(bool isConnected, string? placeholderOverride = null)
    {
        bool connectionChanged = _isConnected != isConnected;
        _isConnected = isConnected;
        _placeholderOverride = placeholderOverride;
        UpdateComposerState();
        UpdateEmptyStateVisuals();
        if (connectionChanged && _messages.Count > 0)
        {
            SyncMessageListIncremental(animateLastMessage: false);
            if (isConnected)
            {
                RaiseEagerOriginalDownloadsNewestFirst(_messages);
            }
        }
    }

    /// <summary>Propagates an incremental <c>.original</c> download state update to visible Photo Stacks.</summary>
    public void NotifyOriginalDownloadStateChanged(string attachmentId, OriginalDownloadState state)
    {
        if (string.IsNullOrEmpty(attachmentId) || state is null)
        {
            return;
        }

        foreach (PhotoStackControl stack in _activePhotoStacks)
        {
            stack.UpdateOriginalDownloadState(attachmentId, state);
        }
    }

    /// <summary>Clears cached attachment dimensions on server disconnect / session change.</summary>
    public void ClearAttachmentDimensionCache() => _attachmentDimensions.Clear();

    /// <summary>Cancels active thumbnail/upload tasks, closes any open Reader Inspector, and resets media stacks on channel or server switch.</summary>
    public void ResetForChannelSwitch()
    {
        _typingEmitter?.OnTargetChanged();
        ClearMessageHighlight();
        CancelEditing(restoreFocus: false);
        CancelReplying(restoreFocus: false);
        DismissComposerNotice();
        DismissMentionAutocomplete();
        CancelPendingHoverTimestamp();
        CloseReaderInspector();
        _previousReactionsByMessageId.Clear();
        CancelPendingLoads();
    }

    private void RaiseEagerOriginalDownloadsNewestFirst(IReadOnlyList<ChatMessage> messages)
    {
        var ids = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        for (int i = messages.Count - 1; i >= 0; i--)
        {
            IReadOnlyList<string>? attachmentIds = messages[i].AttachmentIds;
            if (attachmentIds is null)
            {
                continue;
            }

            for (int j = attachmentIds.Count - 1; j >= 0; j--)
            {
                string id = attachmentIds[j];
                if (AttachmentUploadLimits.IsValidAttachmentId(id) && seen.Add(id))
                {
                    ids.Add(id);
                }
            }
        }

        if (ids.Count > 0)
        {
            EagerOriginalDownloadRequested?.Invoke(this, ids);
        }
    }

    /// <summary>Clears the composer text input and updates the send button state.</summary>
    public void ClearComposer()
    {
        ComposerTextBox.Text = string.Empty;
        _selectedMentionIdentities.Clear();
        _selectedMentionAll = false;
        DismissMentionAutocomplete();
        UpdateSendButtonEnabled();
    }

    /// <summary>Cancels in-flight uploads and clears the pending-attachment thumbnail strip.</summary>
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

    /// <summary>Cancels active thumbnail downloads, typing animations, reader inspector fetches, and pending uploads on teardown.</summary>
    public void CancelPendingLoads()
    {
        _autoFoldTimer?.Stop();
        if (_highlightTimer is not null)
        {
            _highlightTimer.Stop();
            _highlightTimer.Tick -= HighlightTimer_Tick;
            _highlightTimer = null;
        }

        if (_programmaticScrollSettleTimer is not null)
        {
            _programmaticScrollSettleTimer.Stop();
            _programmaticScrollSettleTimer.Tick -= ProgrammaticScrollSettleTimer_Tick;
            _programmaticScrollSettleTimer = null;
        }

        if (_composerNoticeTimer is not null)
        {
            _composerNoticeTimer.Stop();
            _composerNoticeTimer.Tick -= ComposerNoticeTimer_Tick;
            _composerNoticeTimer = null;
        }

        _typingEmitter?.StopImmediately();
        CloseReaderInspector();
        ReleaseReadReceiptLoadScope();
        ReleaseTypingLoadScope();
        StopTypingAnimation();
        DisposePhotoStacks();
        ClearPendingAttachments();
    }

    private void ReleaseTypingLoadScope()
    {
        AvatarLoadScope? previous = Interlocked.Exchange(ref _typingLoadScope, null);
        previous?.CancelAndReleaseOwner();
    }

    private AvatarLoadScope ResetTypingLoadScope()
    {
        var next = new AvatarLoadScope();
        AvatarLoadScope? previous = Interlocked.Exchange(ref _typingLoadScope, next);
        previous?.CancelAndReleaseOwner();
        return next;
    }

    private TypingComposerEmitter EnsureTypingEmitter()
    {
        if (_typingEmitter is null)
        {
            _typingEmitter = new TypingComposerEmitter(DispatchTypingUpdateAsync);
        }

        return _typingEmitter;
    }

    private TypingTarget? GetCurrentTypingTarget()
    {
        if (!_isConnected)
        {
            return null;
        }

        if (IsDirectConversation && !string.IsNullOrWhiteSpace(DirectPeerIdentity))
        {
            return new TypingTarget(IsDirect: true, DirectPeerIdentity.Trim());
        }

        if (!IsDirectConversation && !string.IsNullOrWhiteSpace(ActiveChannelId))
        {
            return new TypingTarget(IsDirect: false, ActiveChannelId.Trim());
        }

        return null;
    }

    private Task DispatchTypingUpdateAsync(TypingTarget target, bool isTyping, CancellationToken cancellationToken)
    {
        Func<bool, string?, string?, CancellationToken, Task>? callback = SendTypingAsync;
        if (callback is null || string.IsNullOrWhiteSpace(target.TargetId))
        {
            return Task.CompletedTask;
        }

        return target.IsDirect
            ? callback(isTyping, null, target.TargetId, cancellationToken)
            : callback(isTyping, target.TargetId, null, cancellationToken);
    }

    /// <summary>Releases the typing emitter cleanly during host teardown.</summary>
    public void DisposeTypingEmitter()
    {
        TypingComposerEmitter? emitter = _typingEmitter;
        _typingEmitter = null;
        emitter?.Dispose();
        ReleaseTypingLoadScope();
    }

    private void ReleaseReadReceiptLoadScope()
    {
        AvatarLoadScope? previous = Interlocked.Exchange(ref _readReceiptLoadScope, null);
        previous?.CancelAndReleaseOwner();
    }

    private AvatarLoadScope ResetReadReceiptLoadScope()
    {
        var next = new AvatarLoadScope();
        AvatarLoadScope? previous = Interlocked.Exchange(ref _readReceiptLoadScope, next);
        previous?.CancelAndReleaseOwner();
        return next;
    }

    private void CloseReaderInspector()
    {
        _inspectedMessageId = null;
        Flyout? flyout = _openInspectorFlyout;
        MessageReaderInspectorFlyout? control = _openInspectorControl;
        _openInspectorFlyout = null;
        _openInspectorControl = null;
        control?.CancelPendingLoads();
        if (flyout is not null)
        {
            try
            {
                flyout.Hide();
            }
            catch (Exception)
            {
            }
        }
    }

    private void DisposePhotoStacks()
    {
        CancelPendingHoverTimestamp();
        _activeDragSwipeAllowed = null;
        bool hadFocus = _focusedPhotoStacks.Count > 0;
        _latestDeliveryCaptionTextBlock = null;
        _latestDeliveryCaptionMessage = null;
        _latestDeliveryReceiptContainer = null;
        _latestDeliverySignature = null;
        _watermarkContainersByMessageId.Clear();
        _watermarkSignatureByMessageId.Clear();
        _messageById.Clear();
        _highlightTargetsByMessageId.Clear();
        foreach (PhotoStackControl stack in _activePhotoStacks)
        {
            stack.GalleryRequested -= PhotoStack_GalleryRequested;
            stack.MediaFocusChanged -= PhotoStack_MediaFocusChanged;
            stack.DragActiveChanged -= PhotoStack_DragActiveChanged;
            stack.InteractionLockChanged -= PhotoStack_InteractionLockChanged;
            stack.PrefetchRequested -= PhotoStack_PrefetchRequested;
            stack.RetryOriginalRequested -= PhotoStack_RetryOriginalRequested;
            stack.EnqueueOriginalRequested -= PhotoStack_EnqueueOriginalRequested;
            stack.CancelPendingLoads();
        }

        _activePhotoStacks.Clear();
        _focusedPhotoStacks.Clear();
        _hoveredPhotoStacks.Clear();
        _draggingPhotoStacks.Clear();
        _swipeTimestampTransforms.Clear();
        _activeSelectionTextElement = null;
        _renderedEntries.Clear();
        _lastRenderedSnapshots = [];
        _timelineSwipeOffsetX = 0.0;
        ClearStickySenderHeader();
        MessagesListPanel.Children.Clear();
        if (hadFocus)
        {
            MediaFocusChanged?.Invoke(this, false);
        }
    }

    private TimelineRenderContext CaptureRenderContext() =>
        new(
            LocalIdentity: _localIdentity,
            IsConnected: _isConnected,
            IsRightToLeft: FlowDirection == FlowDirection.RightToLeft,
            IsDirectConversation: IsDirectConversation);

    private IReadOnlyDictionary<string, MessageDeliveryOverride> CaptureDeliveryOverrides()
    {
        if (_deliveryOverrides.Count == 0)
        {
            return new Dictionary<string, MessageDeliveryOverride>(StringComparer.Ordinal);
        }

        var map = new Dictionary<string, MessageDeliveryOverride>(_deliveryOverrides.Count, StringComparer.Ordinal);
        foreach ((string id, (ChatMessageDeliveryState state, string? errorReason)) in _deliveryOverrides)
        {
            map[id] = new MessageDeliveryOverride(state, errorReason);
        }

        return map;
    }

    private IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> BuildWatermarkMap() =>
        IsDirectConversation
            ? new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal)
            : (WatermarkReadersMapProvider?.Invoke(_messages)
                ?? new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal));

    /// <summary>The newest part of the history that is rendered; older messages stay folded.</summary>
    private IReadOnlyList<ChatMessage> RenderedMessages =>
        _foldedCount == 0 ? _messages : _messages.GetRange(_foldedCount, _messages.Count - _foldedCount);

    /// <summary>Pauses auto-fold while Quick Look is open so its origin thumbnail stays in the timeline.</summary>
    public bool IsAutoFoldSuspended { get; set; }

    private void RestartAutoFoldTimer()
    {
        _autoFoldTimer?.Stop();
        if (!_isAtBottom || TimelineScrollPolicy.ComputeFoldedCount(_messages.Count) <= _foldedCount)
        {
            return;
        }

        if (_autoFoldTimer is null)
        {
            _autoFoldTimer = DispatcherQueue.CreateTimer();
            _autoFoldTimer.Interval = TimeSpan.FromSeconds(TimelineScrollPolicy.FoldIdleDelaySeconds);
            _autoFoldTimer.IsRepeating = false;
            _autoFoldTimer.Tick += (_, _) => FoldOlderMessages();
        }

        _autoFoldTimer.Start();
    }

    private void FoldOlderMessages()
    {
        if (!IsLoaded || !_isAtBottom)
        {
            return;
        }

        if (IsAutoFoldSuspended || _draggingPhotoStacks.Count > 0 || _inspectedMessageId is not null)
        {
            RestartAutoFoldTimer();
            return;
        }

        int target = TimelineScrollPolicy.ComputeFoldedCount(_messages.Count);
        int removeCount = target - _foldedCount;
        if (removeCount <= 0 || _renderedEntries.Count != _messages.Count - _foldedCount)
        {
            return;
        }

        // Drop the oldest rows directly so the visible tail keeps its elements and decoded images.
        for (int i = 0; i < removeCount; i++)
        {
            RemoveEntryVisuals(0);
        }

        _lastRenderedSnapshots = _lastRenderedSnapshots.Skip(removeCount).ToArray();
        _foldedCount = target;
        SyncMessageListIncremental(animateLastMessage: false);
        UpdateShowEarlierVisual();
        ScrollToBottom(disableAnimation: true);
    }

    private void ShowEarlierButton_Click(object sender, RoutedEventArgs e)
    {
        int target = TimelineScrollPolicy.RevealOlder(_foldedCount);
        int insertCount = _foldedCount - target;
        if (insertCount <= 0)
        {
            return;
        }

        double distanceFromBottom = MessagesScrollViewer.ScrollableHeight - MessagesScrollViewer.VerticalOffset;
        _foldedCount = target;

        if (_renderedEntries.Count == _messages.Count - target - insertCount)
        {
            TimelineRenderContext context = CaptureRenderContext();
            IReadOnlyList<TimelineRowSnapshot> snapshots =
                TimelineDiffPlanner.BuildSnapshots(RenderedMessages, context, CaptureDeliveryOverrides());
            IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap = BuildWatermarkMap();
            AvatarLoadScope loadScope = _readReceiptLoadScope ?? ResetReadReceiptLoadScope();
            DateTimeOffset now = DateTimeOffset.Now;
            for (int i = 0; i < insertCount; i++)
            {
                InsertEntryVisuals(
                    i,
                    BuildRenderedEntry(snapshots[i], snapshots, i, context.IsRightToLeft, now, watermarkMap, loadScope));
            }

            _lastRenderedSnapshots = snapshots.Take(insertCount).Concat(_lastRenderedSnapshots).ToArray();
        }

        SyncMessageListIncremental(animateLastMessage: false);
        UpdateShowEarlierVisual();

        // Keep the message under the button where it was instead of jumping to the new top.
        MessagesScrollViewer.UpdateLayout();
        MessagesScrollViewer.ChangeView(
            null,
            Math.Max(0.0, MessagesScrollViewer.ScrollableHeight - distanceFromBottom),
            null,
            disableAnimation: true);
        RestartAutoFoldTimer();
    }

    private void UpdateShowEarlierVisual()
    {
        ShowEarlierButton.Visibility = _foldedCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        ShowEarlierText.Text = $"Show earlier messages ({_foldedCount})";
    }

    private void SyncMessageListIncremental(bool animateLastMessage)
    {
        TimelineRenderContext nextContext = CaptureRenderContext();
        IReadOnlyList<TimelineRowSnapshot> nextSnapshots =
            TimelineDiffPlanner.BuildSnapshots(RenderedMessages, nextContext, CaptureDeliveryOverrides());

        if (_renderedEntries.Count != _lastRenderedSnapshots.Count)
        {
            RebuildMessageList(animateLastMessage: animateLastMessage, forceFullReset: true);
            return;
        }

        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(
            _lastRenderedSnapshots,
            _lastRenderedContext,
            nextSnapshots,
            nextContext);

        switch (plan.Kind)
        {
            case TimelineDiffKind.NoOp:
                SyncOpenInspectorIfPresent();
                UpdateStickySenderHeader();
                return;

            case TimelineDiffKind.Reset:
                RebuildMessageList(animateLastMessage: animateLastMessage, forceFullReset: true);
                return;

            case TimelineDiffKind.PatchInPlace:
            {
                DateTimeOffset now = DateTimeOffset.Now;
                IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap = BuildWatermarkMap();
                AvatarLoadScope loadScope = _readReceiptLoadScope ?? ResetReadReceiptLoadScope();
                ApplyIndexRebuilds(plan.RebuildIndices, nextSnapshots, nextContext.IsRightToLeft, now, watermarkMap, loadScope);
                ApplyDeliveryPatches(plan.PatchDeliveryIndices, nextSnapshots, nextContext.IsRightToLeft, now, watermarkMap, loadScope);
                _lastRenderedSnapshots = nextSnapshots;
                _lastRenderedContext = nextContext;
                SyncOpenInspectorIfPresent();
                UpdateStickySenderHeader();
                return;
            }

            case TimelineDiffKind.AppendTail:
            {
                DateTimeOffset now = DateTimeOffset.Now;
                IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap = BuildWatermarkMap();
                AvatarLoadScope loadScope = _readReceiptLoadScope ?? ResetReadReceiptLoadScope();
                ApplyIndexRebuilds(plan.RebuildIndices, nextSnapshots, nextContext.IsRightToLeft, now, watermarkMap, loadScope);
                ApplyDeliveryPatches(plan.PatchDeliveryIndices, nextSnapshots, nextContext.IsRightToLeft, now, watermarkMap, loadScope);

                for (int i = plan.AppendStartIndex; i < nextSnapshots.Count; i++)
                {
                    RenderedMessageEntry entry = BuildRenderedEntry(nextSnapshots[i], nextSnapshots, i, nextContext.IsRightToLeft, now, watermarkMap, loadScope);
                    InsertEntryVisuals(i, entry);
                    if (animateLastMessage && i == nextSnapshots.Count - 1 && entry.Elements.Count > 0)
                    {
                        PlayEntranceAnimation(entry.Elements[^1], nextSnapshots[i].IsLocal);
                    }
                }

                _lastRenderedSnapshots = nextSnapshots;
                _lastRenderedContext = nextContext;
                SyncOpenInspectorIfPresent();
                UpdateStickySenderHeader();
                return;
            }

            case TimelineDiffKind.TargetedSplice:
            {
                DateTimeOffset now = DateTimeOffset.Now;
                IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap = BuildWatermarkMap();
                AvatarLoadScope loadScope = _readReceiptLoadScope ?? ResetReadReceiptLoadScope();

                if (plan.SpliceIsInsert)
                {
                    RenderedMessageEntry entry = BuildRenderedEntry(nextSnapshots[plan.SpliceIndex], nextSnapshots, plan.SpliceIndex, nextContext.IsRightToLeft, now, watermarkMap, loadScope);
                    InsertEntryVisuals(plan.SpliceIndex, entry);
                }
                else if (plan.SpliceIndex >= 0 && plan.SpliceIndex < _renderedEntries.Count)
                {
                    RemoveEntryVisuals(plan.SpliceIndex);
                }

                ApplyIndexRebuilds(plan.RebuildIndices, nextSnapshots, nextContext.IsRightToLeft, now, watermarkMap, loadScope);
                ApplyDeliveryPatches(plan.PatchDeliveryIndices, nextSnapshots, nextContext.IsRightToLeft, now, watermarkMap, loadScope);
                _lastRenderedSnapshots = nextSnapshots;
                _lastRenderedContext = nextContext;
                SyncOpenInspectorIfPresent();
                UpdateStickySenderHeader();
                return;
            }
        }
    }

    private void ApplyIndexRebuilds(
        IReadOnlyList<int> indices,
        IReadOnlyList<TimelineRowSnapshot> snapshots,
        bool isRtl,
        DateTimeOffset now,
        IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap,
        AvatarLoadScope loadScope)
    {
        foreach (int idx in indices)
        {
            if (idx < 0 || idx >= snapshots.Count || idx >= _renderedEntries.Count)
            {
                continue;
            }

            RenderedMessageEntry nextEntry = BuildRenderedEntry(snapshots[idx], snapshots, idx, isRtl, now, watermarkMap, loadScope);
            ReplaceEntryVisuals(idx, nextEntry);
        }
    }

    private void ApplyDeliveryPatches(
        IReadOnlyList<int> indices,
        IReadOnlyList<TimelineRowSnapshot> snapshots,
        bool isRtl,
        DateTimeOffset now,
        IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap,
        AvatarLoadScope loadScope)
    {
        foreach (int idx in indices)
        {
            if (idx < 0 || idx >= snapshots.Count || idx >= _renderedEntries.Count)
            {
                continue;
            }

            TimelineRowSnapshot next = snapshots[idx];
            RenderedMessageEntry existing = _renderedEntries[idx];
            bool deliveryModeChanged = existing.Snapshot.DeliveryState != next.DeliveryState
                || !string.Equals(existing.Snapshot.DeliveryErrorReason, next.DeliveryErrorReason, StringComparison.Ordinal)
                || existing.Snapshot.ShowDeliveredCaption != next.ShowDeliveredCaption;

            if (deliveryModeChanged)
            {
                // Rebuild only this single row to swap Sending/Failed/Delivered/Watermark chrome safely.
                RenderedMessageEntry rebuilt = BuildRenderedEntry(next, snapshots, idx, isRtl, now, watermarkMap, loadScope);
                ReplaceEntryVisuals(idx, rebuilt);
            }
            else if (next.ShowDeliveredCaption && existing.ReceiptHost is not null)
            {
                existing.Snapshot = next;
                ApplyOutgoingReceiptContent(existing.ReceiptHost, next.Message, loadScope);
            }
        }
    }

    private int GetVisualStartIndex(int entryIndex)
    {
        int offset = 0;
        int limit = Math.Min(entryIndex, _renderedEntries.Count);
        for (int i = 0; i < limit; i++)
        {
            offset += _renderedEntries[i].Elements.Count;
        }

        return offset;
    }

    private void InsertEntryVisuals(int entryIndex, RenderedMessageEntry entry)
    {
        int visualIndex = GetVisualStartIndex(entryIndex);
        for (int i = 0; i < entry.Elements.Count; i++)
        {
            MessagesListPanel.Children.Insert(visualIndex + i, entry.Elements[i]);
        }

        _renderedEntries.Insert(entryIndex, entry);
        RegisterEntryTracking(entry);
    }

    private void ReplaceEntryVisuals(int entryIndex, RenderedMessageEntry nextEntry)
    {
        RenderedMessageEntry oldEntry = _renderedEntries[entryIndex];
        int visualIndex = GetVisualStartIndex(entryIndex);
        DetachEntryTracking(oldEntry);

        for (int i = oldEntry.Elements.Count - 1; i >= 0; i--)
        {
            MessagesListPanel.Children.RemoveAt(visualIndex + i);
        }

        for (int i = 0; i < nextEntry.Elements.Count; i++)
        {
            MessagesListPanel.Children.Insert(visualIndex + i, nextEntry.Elements[i]);
        }

        _renderedEntries[entryIndex] = nextEntry;
        RegisterEntryTracking(nextEntry);
    }

    private void RemoveEntryVisuals(int entryIndex)
    {
        RenderedMessageEntry oldEntry = _renderedEntries[entryIndex];
        int visualIndex = GetVisualStartIndex(entryIndex);
        DetachEntryTracking(oldEntry);

        for (int i = oldEntry.Elements.Count - 1; i >= 0; i--)
        {
            MessagesListPanel.Children.RemoveAt(visualIndex + i);
        }

        _renderedEntries.RemoveAt(entryIndex);
    }

    private void RegisterEntryTracking(RenderedMessageEntry entry)
    {
        ChatMessage message = entry.Snapshot.Message;
        if (!message.IsSystem && !string.IsNullOrEmpty(message.Id))
        {
            _messageById[message.Id] = message;
            if (entry.HighlightBorder is not null)
            {
                _highlightTargetsByMessageId[message.Id] = entry.HighlightBorder;
                bool isHighlighted = string.Equals(_highlightedMessageId, message.Id, StringComparison.Ordinal);
                entry.HighlightBorder.BorderBrush = isHighlighted ? _editHighlightBrush : _transparentBrush;
            }
        }

        if (entry.PhotoStack is not null)
        {
            _activePhotoStacks.Add(entry.PhotoStack);
        }

        if (entry.SwipeTimestampTransform is not null)
        {
            _swipeTimestampTransforms.Add(entry.SwipeTimestampTransform);
        }

        if (entry.WatermarkHost is not null && !string.IsNullOrEmpty(message.Id))
        {
            _watermarkContainersByMessageId[message.Id] = entry.WatermarkHost;
        }

        if (entry.ReceiptHost is not null)
        {
            _latestDeliveryReceiptContainer = entry.ReceiptHost;
            _latestDeliveryCaptionMessage = message;
            _latestDeliveryCaptionTextBlock = entry.DeliveryCaptionTextBlock;
        }
    }

    private void DetachEntryTracking(RenderedMessageEntry entry)
    {
        ChatMessage message = entry.Snapshot.Message;
        if (!message.IsSystem && !string.IsNullOrEmpty(message.Id))
        {
            _messageById.Remove(message.Id);
            if (entry.HighlightBorder is not null
                && _highlightTargetsByMessageId.TryGetValue(message.Id, out Border? trackedHighlight)
                && ReferenceEquals(trackedHighlight, entry.HighlightBorder))
            {
                _highlightTargetsByMessageId.Remove(message.Id);
            }
            if (entry.WatermarkHost is not null
                && _watermarkContainersByMessageId.TryGetValue(message.Id, out ContentControl? trackedHost)
                && ReferenceEquals(trackedHost, entry.WatermarkHost))
            {
                _watermarkContainersByMessageId.Remove(message.Id);
                _watermarkSignatureByMessageId.Remove(message.Id);
            }
        }

        if (entry.ReceiptHost is not null && ReferenceEquals(_latestDeliveryReceiptContainer, entry.ReceiptHost))
        {
            _latestDeliveryReceiptContainer = null;
            _latestDeliveryCaptionMessage = null;
            _latestDeliveryCaptionTextBlock = null;
            _latestDeliverySignature = null;
        }

        if (entry.SwipeTimestampTransform is not null)
        {
            _swipeTimestampTransforms.Remove(entry.SwipeTimestampTransform);
        }

        if (entry.TextElement is not null && ReferenceEquals(_activeSelectionTextElement, entry.TextElement))
        {
            _activeSelectionTextElement = null;
        }

        if (entry.SenderHeaderElement is not null
            && ReferenceEquals(_hiddenInlineHeaderElement, entry.SenderHeaderElement))
        {
            RestoreInlineHeaderVisibility(_hiddenInlineHeaderElement);
            _hiddenInlineHeaderElement = null;
        }

        if (entry.PhotoStack is PhotoStackControl stack)
        {
            bool hadFocus = _focusedPhotoStacks.Count > 0;
            stack.GalleryRequested -= PhotoStack_GalleryRequested;
            stack.MediaFocusChanged -= PhotoStack_MediaFocusChanged;
            stack.DragActiveChanged -= PhotoStack_DragActiveChanged;
            stack.InteractionLockChanged -= PhotoStack_InteractionLockChanged;
            stack.PrefetchRequested -= PhotoStack_PrefetchRequested;
            stack.RetryOriginalRequested -= PhotoStack_RetryOriginalRequested;
            stack.EnqueueOriginalRequested -= PhotoStack_EnqueueOriginalRequested;
            stack.CancelPendingLoads();
            _activePhotoStacks.Remove(stack);
            _focusedPhotoStacks.Remove(stack);
            _hoveredPhotoStacks.Remove(stack);
            _draggingPhotoStacks.Remove(stack);
            if (hadFocus && _focusedPhotoStacks.Count == 0)
            {
                MediaFocusChanged?.Invoke(this, false);
            }
        }
    }

    private void RebuildMessageList(bool animateLastMessage = false, bool forceFullReset = false)
    {
        _ = forceFullReset;
        DisposePhotoStacks();
        MessagesListPanel.Children.Clear();

        TimelineRenderContext context = CaptureRenderContext();
        _lastRenderedContext = context;
        if (_messages.Count == 0)
        {
            _lastRenderedSnapshots = [];
            return;
        }

        DateTimeOffset now = DateTimeOffset.Now;
        IReadOnlyList<TimelineRowSnapshot> snapshots =
            TimelineDiffPlanner.BuildSnapshots(RenderedMessages, context, CaptureDeliveryOverrides());
        IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap = BuildWatermarkMap();
        AvatarLoadScope loadScope = ResetReadReceiptLoadScope();

        for (int i = 0; i < snapshots.Count; i++)
        {
            RenderedMessageEntry entry = BuildRenderedEntry(snapshots[i], snapshots, i, context.IsRightToLeft, now, watermarkMap, loadScope);
            InsertEntryVisuals(i, entry);
            if (animateLastMessage && i == snapshots.Count - 1 && entry.Elements.Count > 0)
            {
                PlayEntranceAnimation(entry.Elements[^1], snapshots[i].IsLocal);
            }
        }

        _lastRenderedSnapshots = snapshots;
        SyncOpenInspectorIfPresent();
        UpdateStickySenderHeader();
    }

    private RenderedMessageEntry BuildRenderedEntry(
        TimelineRowSnapshot snapshot,
        IReadOnlyList<TimelineRowSnapshot> allSnapshots,
        int index,
        bool isRtl,
        DateTimeOffset now,
        IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap,
        AvatarLoadScope loadScope)
    {
        _ = allSnapshots;
        _ = index;
        var entry = new RenderedMessageEntry { Snapshot = snapshot };
        ChatMessage message = snapshot.Message;

        if (message.IsSystem)
        {
            string sysTime = WorkspaceFormatting.FormatChatTimestamp(message.SentAt);
            entry.Elements.Add(CreateSystemCapsule(message, sysTime));
            return entry;
        }

        if (snapshot.ShowTimeSeparator)
        {
            string sepLabel = BubbleGroupingHelper.FormatTimeSeparator(message.SentAt, now);
            entry.Elements.Add(CreateTimeSeparator(sepLabel));
        }

        if (snapshot.ShowSenderHeader)
        {
            Button senderHeader = CreateSenderHeader(message, snapshot.IsLocal);
            entry.SenderHeaderElement = senderHeader;
            entry.GroupId = BuildSenderGroupId(message);
            entry.Elements.Add(senderHeader);
        }

        IReadOnlyList<MessageReader> watermarkReaders =
            !string.IsNullOrEmpty(message.Id) && watermarkMap.TryGetValue(message.Id, out var list)
                ? list
                : [];
        UIElement rowElement = BuildMessageRow(
            message,
            snapshot.Position,
            snapshot.IsLocal,
            isRtl,
            snapshot.ShowDeliveredCaption,
            watermarkReaders,
            loadScope,
            entry);
        entry.RowElement = rowElement;
        entry.Elements.Add(rowElement);
        return entry;
    }

    private Border CreateUnjoinedAttachmentPlaceholder(int attachmentCount)
    {
        string label = attachmentCount > 1
            ? $"Join channel to view images ({attachmentCount})"
            : "Join channel to view image";

        var panel = new StackPanel
        {
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Children =
            {
                new FontIcon
                {
                    Glyph = "\uE8B9",
                    FontSize = 20,
                    Foreground = _mutedTextBrush,
                    HorizontalAlignment = HorizontalAlignment.Center,
                },
                new TextBlock
                {
                    Text = label,
                    FontSize = 11,
                    Foreground = _mutedTextBrush,
                    TextWrapping = TextWrapping.Wrap,
                    TextAlignment = TextAlignment.Center,
                    HorizontalAlignment = HorizontalAlignment.Center,
                },
            },
        };

        var placeholder = new Border
        {
            MinWidth = 180,
            MaxWidth = 240,
            Padding = new Thickness(16, 18, 16, 18),
            CornerRadius = new CornerRadius(PhotoStackMetrics.SingleImageCornerRadius),
            Background = _attachmentPlaceholderBg,
            BorderBrush = _attachmentBorderBrush,
            BorderThickness = new Thickness(0.75),
            Child = panel,
        };
        AutomationProperties.SetName(placeholder, label);
        return placeholder;
    }

    private TextBlock CreateTimeSeparator(string label)
    {
        return new TextBlock
        {
            Text = label,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = _timeSeparatorBrush,
            HorizontalAlignment = HorizontalAlignment.Center,
            TextAlignment = TextAlignment.Center,
            Margin = new Thickness(0, 10, 0, 6),
        };
    }

    private UIElement BuildMessageRow(
        ChatMessage message,
        BubbleGroupPosition position,
        bool isLocal,
        bool isRtl,
        bool isLatestOutgoingDelivered,
        IReadOnlyList<MessageReader> watermarkReaders,
        AvatarLoadScope loadScope,
        RenderedMessageEntry entry)
    {
        bool hasText = !string.IsNullOrEmpty(message.Body);
        IReadOnlyList<string>? attachmentIds = message.AttachmentIds;
        bool hasAttachments = attachmentIds is { Count: > 0 };

        (ChatMessageDeliveryState deliveryState, string? errorReason) =
            _deliveryOverrides.TryGetValue(message.Id, out var ov)
                ? ov
                : (ChatMessageDeliveryState.Sent, null);
        bool isFailed = deliveryState == ChatMessageDeliveryState.Failed;
        bool isSent = deliveryState == ChatMessageDeliveryState.Sent && !message.IsSystem;

        // Vertical stack for optional Photo Stack + bubble (images above text) + optional watermark / delivery receipt row.
        var contentStack = new StackPanel
        {
            Spacing = 4,
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
        };

        UIElement? bubbleTextElement = null;
        string? GetRowSelectedText() => GetSelectedText(bubbleTextElement);

        if (isSent)
        {
            contentStack.ContextFlyout = BuildMessageContextMenu(message, GetRowSelectedText);
        }

        bool tailOnRight = isRtl ? !isLocal : isLocal;
        bool isDeleted = message.DeletedAt is not null;
        EmojiOnlyMessageKind emojiKind = hasText && !isDeleted
            ? EmojiOnlyMessageClassifier.Classify(
                message.Body,
                isDeleted: isDeleted,
                hasAttachments: hasAttachments,
                isFailed: isFailed)
            : EmojiOnlyMessageKind.Standard;
        bool isEmojiOnly = emojiKind != EmojiOnlyMessageKind.Standard;

        double topMargin = position is BubbleGroupPosition.First or BubbleGroupPosition.Single ? 2.0 : 0.0;
        double bottomMargin = position is BubbleGroupPosition.Last or BubbleGroupPosition.Single ? 9.0 : 0.0;
        if (isEmojiOnly)
        {
            topMargin = Math.Max(topMargin, EmojiOnlyMessageClassifier.VerticalSpacing);
            bottomMargin = Math.Max(bottomMargin, EmojiOnlyMessageClassifier.VerticalSpacing);
        }

        if (isDeleted)
        {
            contentStack.ContextFlyout = null;
            contentStack.Children.Add(CreateDeletedTombstoneBubble(isLocal));
        }
        else
        {
            if (!string.IsNullOrWhiteSpace(message.ReplyToId))
            {
                contentStack.Children.Add(CreateQuotedReplyCard(message.ReplyToId, isLocal));
            }

            if (hasAttachments)
            {
                if (_isConnected)
                {
                    var photoStack = new PhotoStackControl
                    {
                        HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
                        Margin = isLocal
                            ? new Thickness(0, 0, IMessageBubbleMetrics.TailWidth, 0)
                            : new Thickness(IMessageBubbleMetrics.TailWidth, 0, 0, 0),
                    };
                    photoStack.SetMessageContextCallbacks(BuildPhotoMessageContextCallbacks(message, isSent));
                    photoStack.Configure(
                        attachmentIds!,
                        LoadAttachmentBytesAsync,
                        AttachmentMetadataProvider,
                        _animationsEnabled,
                        OriginalDownloadStateProvider,
                        OriginalAttachmentBytesProvider,
                        LoadLiveVideoFileAsync,
                        ShouldMuteLivePhotoByDefault,
                        RetentionPolicyProvider,
                        _attachmentDimensions);
                    photoStack.AttachQuickLookFrameStore(_quickLookFrameStore, ResolveMessagesScrollViewportRect);
                    bool showSingleImageTail = BubbleGroupingHelper.ShouldShowSingleImageTail(
                        position, message.Body, attachmentIds!.Count);
                    photoStack.SetShowSingleImageTail(showSingleImageTail, isPhysicalRight: tailOnRight);
                    photoStack.GalleryRequested += PhotoStack_GalleryRequested;
                    photoStack.MediaFocusChanged += PhotoStack_MediaFocusChanged;
                    photoStack.DragActiveChanged += PhotoStack_DragActiveChanged;
                    photoStack.InteractionLockChanged += PhotoStack_InteractionLockChanged;
                    photoStack.PrefetchRequested += PhotoStack_PrefetchRequested;
                    photoStack.RetryOriginalRequested += PhotoStack_RetryOriginalRequested;
                    photoStack.EnqueueOriginalRequested += PhotoStack_EnqueueOriginalRequested;
                    entry.PhotoStack = photoStack;
                    contentStack.Children.Add(photoStack);
                }
                else
                {
                    Border unjoinedPlaceholder = CreateUnjoinedAttachmentPlaceholder(attachmentIds!.Count);
                    unjoinedPlaceholder.HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left;
                    unjoinedPlaceholder.Margin = isLocal
                        ? new Thickness(0, 0, IMessageBubbleMetrics.TailWidth, 0)
                        : new Thickness(IMessageBubbleMetrics.TailWidth, 0, 0, 0);
                    contentStack.Children.Add(unjoinedPlaceholder);
                }
            }

            if (hasText)
            {
                FrameworkElement bubbleElement;
                if (isEmojiOnly)
                {
                    // Bubbleless emoji-only rendering: zero fill, border, tail, ThemeShadow, or shaders.
                    double emojiFontSize = EmojiOnlyMessageClassifier.GetFontSize(emojiKind);
                    var emojiText = new TextBlock
                    {
                        Text = EmojiOnlyMessageClassifier.NormalizeForDisplay(message.Body),
                        FontSize = emojiFontSize,
                        Foreground = _primaryTextBrush,
                        TextWrapping = TextWrapping.Wrap,
                        TextAlignment = isLocal ? TextAlignment.Right : TextAlignment.Left,
                        HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
                        IsTextSelectionEnabled = true,
                        SelectionFlyout = null,
                        IsColorFontEnabled = true,
                        Margin = tailOnRight
                            ? new Thickness(0, 0, IMessageBubbleMetrics.TailWidth, 0)
                            : new Thickness(IMessageBubbleMetrics.TailWidth, 0, 0, 0),
                    };
                    AutomationProperties.SetName(emojiText, message.Body);
                    AttachMessageSelectionGuards(emojiText);
                    bubbleTextElement = emojiText;
                    bubbleElement = emojiText;
                }
                else
                {
                    bool showTail = BubbleGroupingHelper.ShouldShowTail(position);
                    bool isMentionHighlighted = !isLocal
                        && !isFailed
                        && MentionMatcher.IsMentioningUser(message, _localIdentity, IsDirectConversation);
                    MenuFlyout? textContextFlyout = isSent
                        ? BuildMessageContextMenu(message, GetRowSelectedText)
                        : null;

                    bubbleElement = CreateBubbleElement(
                        message.Body,
                        showTail,
                        tailOnRight,
                        isLocal,
                        isFailed,
                        out UIElement textElement,
                        isMentionHighlighted: isMentionHighlighted,
                        mentionIdentities: message.MentionIdentities,
                        mentionAll: !IsDirectConversation && message.MentionAll,
                        textContextFlyout: textContextFlyout);
                    bubbleTextElement = textElement;
                }

                if (isSent)
                {
                    bubbleElement.ContextFlyout = BuildMessageContextMenu(message, GetRowSelectedText);
                }

                entry.TextElement = bubbleTextElement;
                contentStack.Children.Add(bubbleElement);
            }

            // Reaction pills render cleanly below both text bubbles and image-only PhotoStack messages (Tier 3 flat surface).
            if (message.Reactions is { Count: > 0 } && !message.IsSystem)
            {
                contentStack.Children.Add(BuildReactionPillsContainer(message, isLocal, isSent));
            }
            else if (!string.IsNullOrEmpty(message.Id))
            {
                _previousReactionsByMessageId.Remove(message.Id);
            }
        }

        // Localized (edited) / (已编辑) caption (flat secondary text, zero per-row shaders).
        if (message.EditedAt is not null && !message.IsSystem && message.DeletedAt is null)
        {
            var editedCaption = new TextBlock
            {
                Text = LocalizeUi("(edited)", "(已编辑)"),
                FontSize = 10,
                Foreground = _mutedTextBrush,
                HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
                Margin = isLocal
                    ? new Thickness(0, 0, IMessageBubbleMetrics.TailWidth + 2, 0)
                    : new Thickness(IMessageBubbleMetrics.TailWidth + 2, 0, 0, 0),
                IsHitTestVisible = false,
            };
            contentStack.Children.Add(editedCaption);
        }

        // Delivery caption / who-read mini-avatar stack beneath sent messages.
        if (isLocal && deliveryState == ChatMessageDeliveryState.Sending)
        {
            contentStack.Children.Add(CreateSendingCaption());
        }
        else if (isLocal && deliveryState == ChatMessageDeliveryState.Failed)
        {
            contentStack.Children.Add(CreateFailedCaption(message.Id, errorReason));
        }
        else if (isLatestOutgoingDelivered)
        {
            var receiptHost = new ContentControl
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                HorizontalContentAlignment = HorizontalAlignment.Right,
                IsTabStop = false,
                Margin = new Thickness(0, 1, IMessageBubbleMetrics.TailWidth + 2, 0),
            };
            entry.ReceiptHost = receiptHost;
            _latestDeliveryReceiptContainer = receiptHost;
            _latestDeliveryCaptionMessage = message;
            _latestDeliverySignature = null;
            ApplyOutgoingReceiptContent(receiptHost, message, loadScope);
            entry.DeliveryCaptionTextBlock = _latestDeliveryCaptionTextBlock;
            contentStack.Children.Add(receiptHost);
        }
        else if (isSent && !IsDirectConversation && !string.IsNullOrEmpty(message.Id))
        {
            var watermarkHost = new ContentControl
            {
                HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
                HorizontalContentAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
                IsTabStop = false,
                Margin = isLocal
                    ? new Thickness(0, 1, IMessageBubbleMetrics.TailWidth + 2, 0)
                    : new Thickness(IMessageBubbleMetrics.TailWidth + 2, 1, 0, 0),
            };
            entry.WatermarkHost = watermarkHost;
            _watermarkContainersByMessageId[message.Id] = watermarkHost;
            _watermarkSignatureByMessageId.Remove(message.Id);
            ApplyWatermarkStackContent(watermarkHost, message, watermarkReaders, loadScope);
            contentStack.Children.Add(watermarkHost);
        }

        // Hover-reveal / swipe-peek short monospaced timestamp beside the bubble row.
        var timestampTransform = new TranslateTransform();
        entry.SwipeTimestampTransform = timestampTransform;
        var hoverTimestamp = new TextBlock
        {
            Text = WorkspaceFormatting.FormatChatTimestamp(message.SentAt),
            FontSize = 10,
            Foreground = _tertiaryTextBrush,
            VerticalAlignment = VerticalAlignment.Bottom,
            Opacity = 0.0,
            Margin = new Thickness(5, 0, 5, 6),
            IsHitTestVisible = false,
            RenderTransform = timestampTransform,
        };

        var rowGrid = new Grid
        {
            Margin = new Thickness(
                isLocal ? 48 : 0,
                topMargin,
                isLocal ? 0 : 48,
                bottomMargin),
            Background = _transparentBrush,
        };
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = isLocal ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = isLocal ? GridLength.Auto : new GridLength(1, GridUnitType.Star) });

        bool isHighlighted = !string.IsNullOrEmpty(message.Id)
            && string.Equals(_highlightedMessageId, message.Id, StringComparison.Ordinal);
        var highlightBorder = new Border
        {
            BorderThickness = new Thickness(2),
            BorderBrush = isHighlighted ? _editHighlightBrush : _transparentBrush,
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(1),
            Margin = new Thickness(-3),
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Child = contentStack,
        };
        entry.HighlightBorder = highlightBorder;

        if (isLocal)
        {
            hoverTimestamp.HorizontalAlignment = HorizontalAlignment.Right;
            Grid.SetColumn(hoverTimestamp, 0);
            Grid.SetColumn(highlightBorder, 1);
            rowGrid.Children.Add(hoverTimestamp);
            rowGrid.Children.Add(highlightBorder);
        }
        else
        {
            hoverTimestamp.HorizontalAlignment = HorizontalAlignment.Left;
            Grid.SetColumn(highlightBorder, 0);
            Grid.SetColumn(hoverTimestamp, 1);
            rowGrid.Children.Add(highlightBorder);
            rowGrid.Children.Add(hoverTimestamp);
        }

        bool hovering = false;
        void ResizeBubble(double rowWidth)
        {
            if (rowWidth > 0)
            {
                contentStack.MaxWidth = HoverTimestampPolicy.ComputeMaxBubbleWidth(rowWidth, hovering);
            }
        }

        // Bound the Auto column on its first measure, before the row has an ActualWidth.
        ResizeBubble(Math.Max(180, MessagesListPanel.ActualWidth - 48));
        rowGrid.SizeChanged += (_, args) =>
        {
            // A reflow changes only the height; resizing again then would undo the hover width.
            if (args.NewSize.Width != args.PreviousSize.Width)
            {
                ResizeBubble(args.NewSize.Width);
            }
        };
        rowGrid.PointerEntered += (_, _) =>
        {
            hovering = true;
            UpdateTimestampHover(contentStack, hoverTimestamp, rowGrid.ActualWidth, true);
        };
        rowGrid.PointerExited += (_, _) =>
        {
            hovering = false;
            UpdateTimestampHover(contentStack, hoverTimestamp, rowGrid.ActualWidth, false);
        };

        return rowGrid;
    }

    internal void UpdateTimestampHover(StackPanel stack, TextBlock timestamp, double width, bool hovering)
    {
        stack.MaxWidth = HoverTimestampPolicy.ComputeMaxBubbleWidth(width, hovering);
        if (hovering)
        {
            ScheduleHoverTimestampReveal(timestamp);
            return;
        }

        if (ReferenceEquals(_pendingHoverTimestamp, timestamp))
        {
            CancelPendingHoverTimestamp();
        }

        SetElementOpacity(timestamp, 0.0);
    }

    private void ScheduleHoverTimestampReveal(TextBlock timestamp)
    {
        CancelPendingHoverTimestamp();
        _pendingHoverTimestamp = timestamp;

        if (DispatcherQueue is not { } queue)
        {
            SetElementOpacity(timestamp, 1.0);
            return;
        }

        if (_hoverTimestampTimer is null)
        {
            _hoverTimestampTimer = queue.CreateTimer();
            _hoverTimestampTimer.IsRepeating = false;
            _hoverTimestampTimer.Tick += HoverTimestampTimer_Tick;
        }

        _hoverTimestampTimer.Interval = TimeSpan.FromMilliseconds(HoverTimestampPolicy.DwellMilliseconds);
        _hoverTimestampTimer.Start();
    }

    private void HoverTimestampTimer_Tick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args)
    {
        TextBlock? target = _pendingHoverTimestamp;
        _pendingHoverTimestamp = null;
        if (target is not null)
        {
            SetElementOpacity(target, 1.0);
        }
    }

    private void CancelPendingHoverTimestamp()
    {
        _hoverTimestampTimer?.Stop();
        _pendingHoverTimestamp = null;
    }

    private void SetElementOpacity(UIElement element, double targetOpacity)
    {
        if (!_animationsEnabled)
        {
            element.Opacity = targetOpacity;
            return;
        }

        var anim = new DoubleAnimation
        {
            To = targetOpacity,
            Duration = TimeSpan.FromMilliseconds(140),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut },
        };
        var sb = new Storyboard();
        Storyboard.SetTarget(anim, element);
        Storyboard.SetTargetProperty(anim, "Opacity");
        sb.Children.Add(anim);
        sb.Begin();
    }

    private void PlayEntranceAnimation(UIElement rowElement, bool isOutgoing)
    {
        (double offsetX, double offsetY) = BubbleEntranceMotion.GetInitialOffset(isOutgoing, _animationsEnabled);
        double initialScale = BubbleEntranceMotion.GetInitialScale(isOutgoing, _animationsEnabled);
        int durationMs = BubbleEntranceMotion.GetDurationMs(isOutgoing, _animationsEnabled);

        var sb = new Storyboard();
        rowElement.Opacity = 0.0;

        var fade = new DoubleAnimation
        {
            From = 0.0,
            To = 1.0,
            Duration = TimeSpan.FromMilliseconds(Math.Min(durationMs, 180)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut },
        };
        Storyboard.SetTarget(fade, rowElement);
        Storyboard.SetTargetProperty(fade, "Opacity");
        sb.Children.Add(fade);

        if (_animationsEnabled)
        {
            var translate = new TranslateTransform { X = offsetX, Y = offsetY };
            var scale = new ScaleTransform { ScaleX = initialScale, ScaleY = initialScale };
            rowElement.RenderTransformOrigin = isOutgoing
                ? new global::Windows.Foundation.Point(1.0, 1.0)
                : new global::Windows.Foundation.Point(0.0, 1.0);
            rowElement.RenderTransform = new TransformGroup
            {
                Children = { scale, translate },
            };

            var easing = new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = 0.22 };
            var duration = TimeSpan.FromMilliseconds(durationMs);

            var moveX = new DoubleAnimation { From = offsetX, To = 0.0, Duration = duration, EasingFunction = easing };
            Storyboard.SetTarget(moveX, translate);
            Storyboard.SetTargetProperty(moveX, "X");
            sb.Children.Add(moveX);

            var moveY = new DoubleAnimation { From = offsetY, To = 0.0, Duration = duration, EasingFunction = easing };
            Storyboard.SetTarget(moveY, translate);
            Storyboard.SetTargetProperty(moveY, "Y");
            sb.Children.Add(moveY);

            var scaleX = new DoubleAnimation { From = initialScale, To = 1.0, Duration = duration, EasingFunction = easing };
            Storyboard.SetTarget(scaleX, scale);
            Storyboard.SetTargetProperty(scaleX, "ScaleX");
            sb.Children.Add(scaleX);

            var scaleY = new DoubleAnimation { From = initialScale, To = 1.0, Duration = duration, EasingFunction = easing };
            Storyboard.SetTarget(scaleY, scale);
            Storyboard.SetTargetProperty(scaleY, "ScaleY");
            sb.Children.Add(scaleY);
        }

        sb.Begin();
    }

    private FrameworkElement CreateBubbleElement(
        string body,
        bool showTail,
        bool tailOnRight,
        bool isLocal,
        bool isFailed,
        out UIElement textElement,
        bool isFriend = false,
        bool isPrivateMessage = false,
        bool isMentionHighlighted = false,
        IReadOnlyList<string>? mentionIdentities = null,
        bool mentionAll = false,
        MenuFlyout? textContextFlyout = null)
    {
        (SolidColorBrush Background, SolidColorBrush Border)? tint = isMentionHighlighted
            ? (_mentionBubbleWashBrush, _mentionBubbleBorderBrush)
            : ResolveBubbleTint(isFriend, isPrivateMessage, isFailed);
        bool useWhiteText = isLocal && !isFailed && !isFriend && !isPrivateMessage;
        SolidColorBrush fgBrush = useWhiteText ? _whiteBrush : (tint is null ? _incomingTextBrush : _primaryTextBrush);
        SolidColorBrush linkBrush = useWhiteText ? _whiteBrush : _linkIncomingBrush;

        UIElement textContent = BuildRichOrPlainText(
            body,
            fgBrush,
            linkBrush,
            isOutgoingBlue: useWhiteText,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            textContextFlyout: textContextFlyout);
        textElement = textContent;

        if (isMentionHighlighted)
        {
            var accentRow = new Grid { ColumnSpacing = 8 };
            accentRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            accentRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var accentBar = new Border
            {
                Width = MentionUiTokens.HighlightAccentBarWidth,
                CornerRadius = new CornerRadius(MentionUiTokens.HighlightAccentBarWidth / 2.0),
                Background = _mentionAccentBarBrush,
                Margin = new Thickness(0, 1, 0, 1),
                VerticalAlignment = VerticalAlignment.Stretch,
            };
            Grid.SetColumn(accentBar, 0);
            if (textContent is FrameworkElement textFe)
            {
                Grid.SetColumn(textFe, 1);
            }
            accentRow.Children.Add(accentBar);
            accentRow.Children.Add(textContent);
            textContent = accentRow;
        }

        // Spine alignment: always reserve the tail gutter on the sender edge. The tail draws into it.
        double tailGutter = IMessageBubbleMetrics.TailWidth;
        var surface = new MacSurface
        {
            Tail = !showTail ? MacBubbleTail.None : tailOnRight ? MacBubbleTail.Right : MacBubbleTail.Left,
        };
        if (tint is { } colors)
        {
            surface.Radius = IMessageBubbleMetrics.OuterCornerRadius;
            surface.Fill = colors.Background;
            surface.Stroke = colors.Border;
        }
        else
        {
            surface.Style = (Style)Application.Current.Resources[
                isLocal ? "MacOutgoingSurfaceStyle" : "MacIncomingSurfaceStyle"];
        }

        // The transparent background keeps the whole bubble clickable for its context menu.
        return new Grid
        {
            Background = _transparentBrush,
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Margin = tailOnRight
                ? new Thickness(0, 0, tailGutter, 0)
                : new Thickness(tailGutter, 0, 0, 0),
            Children =
            {
                surface,
                new Border { Padding = new Thickness(14, 9, 14, 9), Child = textContent },
            },
        };
    }

    private UIElement BuildRichOrPlainText(
        string body,
        SolidColorBrush fgBrush,
        SolidColorBrush linkBrush,
        bool isOutgoingBlue = false,
        IReadOnlyList<string>? mentionIdentities = null,
        bool mentionAll = false,
        MenuFlyout? textContextFlyout = null)
    {
        bool hasUrls = HttpUrlRegex.IsMatch(body);
        IReadOnlyList<MentionSegment> mentionSegments = MentionTokenizer.Tokenize(body, mentionIdentities, mentionAll);
        bool hasMentions = mentionSegments.Any(s => s.Kind != MentionSegmentKind.Text);

        if (!hasUrls && !hasMentions)
        {
            var plain = new TextBlock
            {
                Text = body,
                FontSize = 13,
                LineHeight = 17,
                CharacterSpacing = -8,
                Foreground = fgBrush,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true,
                SelectionFlyout = null,
                ContextFlyout = textContextFlyout,
            };
            AttachMessageSelectionGuards(plain);
            return plain;
        }

        var rich = new RichTextBlock
        {
            FontSize = 13,
            LineHeight = 17,
            CharacterSpacing = -8,
            Foreground = fgBrush,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
            SelectionFlyout = null,
            ContextFlyout = textContextFlyout,
        };
        AttachMessageSelectionGuards(rich);
        var paragraph = new Paragraph();

        foreach (MentionSegment segment in mentionSegments)
        {
            if (segment.Kind == MentionSegmentKind.Text)
            {
                AppendTextWithUrls(paragraph, segment.Text, linkBrush);
                continue;
            }

            bool isSelfOrAll = segment.Kind == MentionSegmentKind.All
                || (!string.IsNullOrWhiteSpace(_localIdentity)
                    && string.Equals(segment.Identity, _localIdentity, StringComparison.Ordinal));

            var pill = new Border
            {
                CornerRadius = new CornerRadius(MentionUiTokens.PillCornerRadius),
                Padding = new Thickness(
                    MentionUiTokens.PillHorizontalPadding,
                    MentionUiTokens.PillVerticalPadding,
                    MentionUiTokens.PillHorizontalPadding,
                    MentionUiTokens.PillVerticalPadding),
                Background = isOutgoingBlue
                    ? _mentionOutgoingPillBgBrush
                    : (isSelfOrAll
                        ? _mentionBubbleWashBrush
                        : (_isLightTheme ? BrushFromArgb(0x1A, 0x1D, 0x4E, 0xD8) : BrushFromArgb(0x30, 0x93, 0xC5, 0xFD))),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = segment.Text,
                    FontSize = 13,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = isOutgoingBlue
                        ? _whiteBrush
                        : (isSelfOrAll ? _mentionSelfPillFgBrush : _mentionUserPillFgBrush),
                },
            };

            if (segment.Kind == MentionSegmentKind.User && !string.IsNullOrWhiteSpace(segment.Identity))
            {
                string targetIdentity = segment.Identity!;
                bool isSelfTarget = !string.IsNullOrWhiteSpace(_localIdentity)
                    && string.Equals(targetIdentity, _localIdentity, StringComparison.Ordinal);
                string? targetHandle = ResolvedIdentitySummary.ResolvePreferredHandle(username: null, targetIdentity);
                string tooltipLabel = targetHandle is not null
                    ? $"@{targetHandle}"
                    : DirectMessageDisplayHelper.ResolveTitle(DirectPeerDisplayNameProvider?.Invoke(targetIdentity), username: null, targetIdentity);
                AutomationProperties.SetName(pill, $"Mention {tooltipLabel}");
                ToolTipService.SetToolTip(pill, isSelfTarget ? $"{tooltipLabel} (you)" : $"{tooltipLabel} — Click to message");
                pill.Tapped += (_, args) =>
                {
                    args.Handled = true;
                    ShowMentionProfileFlyout(pill, targetIdentity, isSelfTarget);
                };
            }

            paragraph.Inlines.Add(new InlineUIContainer { Child = pill });
        }

        rich.Blocks.Add(paragraph);
        return rich;
    }

    private static void AppendTextWithUrls(Paragraph paragraph, string text, SolidColorBrush linkBrush)
    {
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        if (!HttpUrlRegex.IsMatch(text))
        {
            paragraph.Inlines.Add(new Run { Text = text });
            return;
        }

        int cursor = 0;
        foreach (Match match in HttpUrlRegex.Matches(text))
        {
            if (match.Index > cursor)
            {
                paragraph.Inlines.Add(new Run { Text = text[cursor..match.Index] });
            }

            string rawUrl = match.Value.TrimEnd('.', ',', ';', ')', ']');
            if (Uri.TryCreate(rawUrl, UriKind.Absolute, out Uri? uri)
                && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps))
            {
                var link = new Hyperlink
                {
                    NavigateUri = uri,
                    Foreground = linkBrush,
                    UnderlineStyle = UnderlineStyle.Single,
                };
                link.Inlines.Add(new Run { Text = rawUrl });
                paragraph.Inlines.Add(link);

                if (rawUrl.Length < match.Value.Length)
                {
                    paragraph.Inlines.Add(new Run { Text = match.Value[rawUrl.Length..] });
                }
            }
            else
            {
                paragraph.Inlines.Add(new Run { Text = match.Value });
            }

            cursor = match.Index + match.Length;
        }

        if (cursor < text.Length)
        {
            paragraph.Inlines.Add(new Run { Text = text[cursor..] });
        }
    }

    private void ShowMentionProfileFlyout(FrameworkElement anchor, string targetIdentity, bool isSelf)
    {
        MentionCandidate? candidate = MentionCandidatesProvider?.Invoke()
            .FirstOrDefault(c => !c.IsAll && string.Equals(c.Identity, targetIdentity, StringComparison.Ordinal));
        string displayName = DirectMessageDisplayHelper.ResolveTitle(
            candidate?.DisplayName ?? DirectPeerDisplayNameProvider?.Invoke(targetIdentity),
            username: null,
            targetIdentity);
        bool isOnline = candidate?.IsOnline == true || candidate?.IsInActiveChannel == true;
        (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(targetIdentity);

        var avatar = new Border
        {
            Width = 36,
            Height = 36,
            CornerRadius = new CornerRadius(18),
            Background = BrushFromArgb(0xFF, r, g, b),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = AvatarFallbackStyle.GetInitialCharacter(displayName, targetIdentity),
                FontSize = 15,
                FontWeight = FontWeights.SemiBold,
                Foreground = _whiteBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };

        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        header.Children.Add(avatar);
        header.Children.Add(new StackPanel
        {
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 1,
            Children =
            {
                new TextBlock { Text = displayName, FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = _primaryTextBrush },
                new TextBlock { Text = DirectMessageDisplayHelper.ResolveSubtitle(username: null, targetIdentity, isOnline), FontSize = 11, Foreground = _mutedTextBrush },
            },
        });

        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        var content = new StackPanel { Spacing = 10, MinWidth = 220, Padding = new Thickness(4) };
        content.Children.Add(header);

        var dmButton = new Button
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            IsEnabled = !isSelf,
            Content = isSelf ? "That's you" : "Direct Message",
        };
        dmButton.Click += (_, _) =>
        {
            flyout.Hide();
            if (!isSelf)
            {
                DirectMessageRequested?.Invoke(this, targetIdentity);
            }
        };
        content.Children.Add(dmButton);
        flyout.Content = content;
        flyout.ShowAt(anchor);
    }

    /// <summary>
    /// Refreshes per-message watermark mini-avatar stacks, the latest outgoing inline reader summary
    /// (or DM peer receipt row), and any open Reader Inspector Flyout reactively in place without
    /// rebuilding message bubbles or Photo Stacks.
    /// </summary>
    public void RefreshReadReceiptCaption()
    {
        if (_messages.Count == 0)
        {
            return;
        }

        IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> watermarkMap =
            IsDirectConversation
                ? new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal)
                : (WatermarkReadersMapProvider?.Invoke(_messages)
                    ?? new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal));

        AvatarLoadScope? scope = _readReceiptLoadScope;
        if (scope is null)
        {
            scope = ResetReadReceiptLoadScope();
        }

        if (_latestDeliveryReceiptContainer is { } host && _latestDeliveryCaptionMessage is { } msg)
        {
            ApplyOutgoingReceiptContent(host, msg, scope);
        }
        else if (_latestDeliveryCaptionTextBlock is { } block && _latestDeliveryCaptionMessage is { } legacyMsg)
        {
            string next = ReadReceiptCaptionProvider?.Invoke(legacyMsg) ?? "Delivered";
            if (!string.Equals(block.Text, next, StringComparison.Ordinal))
            {
                block.Text = next;
            }
        }

        if (!IsDirectConversation)
        {
            foreach ((string messageId, ContentControl watermarkHost) in _watermarkContainersByMessageId)
            {
                if (!_messageById.TryGetValue(messageId, out ChatMessage? targetMsg))
                {
                    continue;
                }

                IReadOnlyList<MessageReader> readers = watermarkMap.TryGetValue(messageId, out var list) ? list : [];
                ApplyWatermarkStackContent(watermarkHost, targetMsg, readers, scope);
            }
        }

        SyncOpenInspectorIfPresent();
    }

    private PhotoMessageContextCallbacks BuildPhotoMessageContextCallbacks(ChatMessage message, bool isSent)
    {
        bool canReactOrReply = MessagePermissionsPolicy.CanReactOrReply(message, isSent);
        bool canEdit = MessagePermissionsPolicy.CanEdit(message, _localIdentity, isSent);
        bool canManage = !IsDirectConversation && CanManageMessagesProvider?.Invoke() == true;
        bool canDelete = MessagePermissionsPolicy.CanDelete(
            message,
            _localIdentity,
            canManageMessages: canManage,
            isDirectConversation: IsDirectConversation,
            isSent: isSent);

        return new PhotoMessageContextCallbacks(
            Message: message,
            IsSent: isSent,
            CanReact: canReactOrReply,
            CanReply: canReactOrReply,
            CanEdit: canEdit,
            CanShowReadBy: canReactOrReply,
            CanDelete: canDelete,
            OnToggleReaction: emoji => MessageReactionToggleRequested?.Invoke(this, new MessageReactionRequest(message, emoji)),
            OnMoreEmoji: anchor => ShowMoreEmojiFlyout(message, anchor),
            OnReply: () => StartReplying(message),
            OnEdit: () => StartEditing(message),
            OnShowReadBy: () => OpenReaderInspector(message, GetPreferredInspectorAnchor(message)),
            OnDelete: () => MessageDeleteRequested?.Invoke(this, message),
            OnCopyText: CopyTextToClipboard);
    }

    private Border CreateDeletedTombstoneBubble(bool isLocal)
    {
        string text = LocalizeUi("This message was deleted", "此消息已删除");
        var block = new TextBlock
        {
            Text = text,
            FontSize = 13,
            FontStyle = global::Windows.UI.Text.FontStyle.Italic,
            Foreground = _mutedTextBrush,
            TextWrapping = TextWrapping.Wrap,
        };
        var border = new Border
        {
            Padding = new Thickness(12, 8, 12, 8),
            CornerRadius = new CornerRadius(IMessageBubbleMetrics.OuterCornerRadius),
            Background = _tombstoneBgBrush,
            BorderBrush = _tombstoneBorderBrush,
            BorderThickness = new Thickness(0.75),
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Margin = isLocal
                ? new Thickness(0, 0, IMessageBubbleMetrics.TailWidth, 0)
                : new Thickness(IMessageBubbleMetrics.TailWidth, 0, 0, 0),
            Child = block,
        };
        AutomationProperties.SetName(border, text);
        return border;
    }

    private Button CreateQuotedReplyCard(string replyToId, bool isLocal)
    {
        bool found = _messageById.TryGetValue(replyToId, out ChatMessage? target);
        if (!found)
        {
            target = _messages.FirstOrDefault(m => string.Equals(m.Id, replyToId, StringComparison.Ordinal));
            found = target is not null;
        }

        bool targetDeleted = found && target!.DeletedAt is not null;

        string senderLabel;
        string previewText;
        bool isUnavailable = !found || targetDeleted;
        if (targetDeleted)
        {
            senderLabel = LocalizeUi("Reply", "回复");
            previewText = LocalizeUi("Original message was deleted", "原消息已删除");
        }
        else if (!found || target is null)
        {
            senderLabel = LocalizeUi("Reply", "回复");
            previewText = LocalizeUi("Original message unavailable", "原消息不可用");
        }
        else
        {
            senderLabel = string.IsNullOrWhiteSpace(target.SenderDisplayName) ? target.SenderIdentity : target.SenderDisplayName;
            string bodyPreview = (target.Body ?? string.Empty).Replace("\r\n", " ", StringComparison.Ordinal).Replace('\n', ' ').Trim();
            previewText = bodyPreview.Length > 0
                ? bodyPreview
                : (target.AttachmentIds is { Count: > 0 } ? DirectMessageFormatter.ImagePlaceholder : string.Empty);
        }

        var grid = new Grid { ColumnSpacing = 7 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var accentBar = new Border
        {
            Width = 2.5,
            CornerRadius = new CornerRadius(1.25),
            Background = isUnavailable ? _mutedTextBrush : _replyBannerAccentBrush,
            VerticalAlignment = VerticalAlignment.Stretch,
        };
        Grid.SetColumn(accentBar, 0);

        var textStack = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
        if (!isUnavailable)
        {
            textStack.Children.Add(new TextBlock
            {
                Text = senderLabel,
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = _replyBannerAccentBrush,
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
        }

        textStack.Children.Add(new TextBlock
        {
            Text = previewText,
            FontSize = 11.5,
            FontStyle = isUnavailable ? global::Windows.UI.Text.FontStyle.Italic : global::Windows.UI.Text.FontStyle.Normal,
            Foreground = _mutedTextBrush,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(textStack, 1);
        grid.Children.Add(accentBar);
        grid.Children.Add(textStack);

        var card = new Border
        {
            Padding = new Thickness(8, 5, 8, 5),
            CornerRadius = new CornerRadius(8),
            Background = _quoteCardBgBrush,
            BorderBrush = _quoteCardBorderBrush,
            BorderThickness = new Thickness(0.75),
            Child = grid,
        };

        var btn = new Button
        {
            Padding = new Thickness(0),
            MinWidth = 0,
            MinHeight = 0,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(8),
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Margin = isLocal
                ? new Thickness(0, 0, IMessageBubbleMetrics.TailWidth, 0)
                : new Thickness(IMessageBubbleMetrics.TailWidth, 0, 0, 0),
            Content = card,
        };
        ReaderAvatarStackHelper.ApplyTransparentButtonResources(btn, _isLightTheme);
        AutomationProperties.SetName(btn, $"Reply to {senderLabel}: {previewText}");
        btn.Click += (_, _) =>
        {
            if (targetDeleted)
            {
                ShowComposerNotice(LocalizeUi("Original message was deleted", "原消息已删除"), isWarning: false);
            }
            else if (!found)
            {
                ShowComposerNotice(LocalizeUi("Original message unavailable", "原消息不可用"), isWarning: false);
            }
            else
            {
                ScrollAndHighlightMessage(replyToId);
            }
        };
        return btn;
    }

    private StackPanel BuildReactionPillsContainer(ChatMessage message, bool isLocal, bool isSent)
    {
        IReadOnlyList<MessageReactionSummary> reactions = message.Reactions ?? [];
        _previousReactionsByMessageId.TryGetValue(message.Id, out IReadOnlyList<MessageReactionSummary>? prevReactions);

        var outerStack = new StackPanel
        {
            Spacing = 4,
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Margin = isLocal
                ? new Thickness(0, 2, IMessageBubbleMetrics.TailWidth, 0)
                : new Thickness(IMessageBubbleMetrics.TailWidth, 2, 0, 0),
        };

        const int maxPerRow = 5;
        StackPanel? currentRow = null;
        int countInRow = 0;

        void EnsureRow()
        {
            if (currentRow is null || countInRow >= maxPerRow)
            {
                currentRow = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 4,
                    HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
                };
                outerStack.Children.Add(currentRow);
                countInRow = 0;
            }
        }

        foreach (MessageReactionSummary reaction in reactions)
        {
            EnsureRow();
            string emoji = reaction.Emoji;
            bool isActive = reaction.ReactedByMe;
            var pillContent = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 4,
                VerticalAlignment = VerticalAlignment.Center,
            };
            pillContent.Children.Add(new TextBlock
            {
                Text = emoji,
                FontSize = 13,
                IsColorFontEnabled = true,
                VerticalAlignment = VerticalAlignment.Center,
            });
            pillContent.Children.Add(new TextBlock
            {
                Text = reaction.Count.ToString(CultureInfo.InvariantCulture),
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                FontFamily = _monoFontFamily,
                Foreground = isActive ? _reactionActiveTextBrush : _mutedTextBrush,
                VerticalAlignment = VerticalAlignment.Center,
            });

            var pillButton = new Button
            {
                MinHeight = 24,
                MinWidth = 0,
                Padding = new Thickness(7, 3, 7, 3),
                CornerRadius = new CornerRadius(12),
                Background = isActive ? _reactionActiveBgBrush : _reactionInactiveBgBrush,
                BorderBrush = isActive ? _reactionActiveBorderBrush : _reactionInactiveBorderBrush,
                BorderThickness = new Thickness(isActive ? 1.0 : 0.75),
                Content = pillContent,
                IsEnabled = isSent && _isConnected,
            };
            string a11y = isActive
                ? $"{emoji}, {reaction.Count} reactions, reacted by you"
                : $"{emoji}, {reaction.Count} reactions";
            AutomationProperties.SetName(pillButton, a11y);
            UiMotionHelper.AttachPressFeedback(pillButton, () => _animationsEnabled);

            // Pop newly added or changed reaction pills; crossfade active toggle state.
            MessageReactionSummary? prev = prevReactions?.FirstOrDefault(r => string.Equals(r.Emoji, emoji, StringComparison.Ordinal));
            if (prevReactions is not null)
            {
                if (prev is null)
                {
                    UiMotionHelper.PlayBadgePop(pillButton, _animationsEnabled, fromScale: 0.80, animateOpacity: true);
                }
                else if (prev.Count != reaction.Count || prev.ReactedByMe != reaction.ReactedByMe)
                {
                    UiMotionHelper.PlayBadgePop(pillButton, _animationsEnabled, fromScale: 0.88, animateOpacity: false);
                }
            }

            pillButton.Click += (_, _) =>
                MessageReactionToggleRequested?.Invoke(this, new MessageReactionRequest(message, emoji));
            currentRow!.Children.Add(pillButton);
            countInRow++;
        }

        if (MessagePermissionsPolicy.CanReactOrReply(message, isSent) && _isConnected)
        {
            EnsureRow();
            var addReactionBtn = new Button
            {
                Width = 24,
                Height = 24,
                MinWidth = 24,
                MinHeight = 24,
                Padding = new Thickness(0),
                CornerRadius = new CornerRadius(12),
                Background = _reactionInactiveBgBrush,
                BorderBrush = _reactionInactiveBorderBrush,
                BorderThickness = new Thickness(0.75),
                Content = new FontIcon
                {
                    Glyph = "\uE710",
                    FontSize = 10,
                    Foreground = _mutedTextBrush,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
            AutomationProperties.SetName(addReactionBtn, LocalizeUi("Add reaction", "添加表情回应"));
            ToolTipService.SetToolTip(addReactionBtn, LocalizeUi("Add reaction", "添加表情回应"));
            UiMotionHelper.AttachPressFeedback(addReactionBtn, () => _animationsEnabled);
            addReactionBtn.Click += (_, _) => ShowMoreEmojiFlyout(message, addReactionBtn);
            currentRow!.Children.Add(addReactionBtn);
        }

        if (!string.IsNullOrEmpty(message.Id))
        {
            _previousReactionsByMessageId[message.Id] = reactions.ToArray();
        }

        return outerStack;
    }

    private void ShowMoreEmojiFlyout(ChatMessage message, FrameworkElement anchor)
    {
        if (!MessagePermissionsPolicy.CanReactOrReply(message) || anchor.XamlRoot is null)
        {
            return;
        }

        var flyout = new Flyout { Placement = FlyoutPlacementMode.Top };
        var root = new StackPanel { Spacing = 8, Width = 248, Padding = new Thickness(4) };

        var grid = new Grid { ColumnSpacing = 4, RowSpacing = 4 };
        const int cols = 6;
        for (int c = 0; c < cols; c++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        }

        IReadOnlyList<string> emojis = MessageReactionPolicy.ExtendedPickerEmojis;
        int rows = (emojis.Count + cols - 1) / cols;
        for (int r = 0; r < rows; r++)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        }

        for (int i = 0; i < emojis.Count; i++)
        {
            string emoji = emojis[i];
            var btn = new Button
            {
                Width = 34,
                Height = 32,
                MinWidth = 34,
                MinHeight = 32,
                Padding = new Thickness(0),
                CornerRadius = new CornerRadius(8),
                Background = _transparentBrush,
                BorderThickness = new Thickness(0),
                Content = new TextBlock
                {
                    Text = emoji,
                    FontSize = 16,
                    IsColorFontEnabled = true,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
            UiMotionHelper.AttachPressFeedback(btn, () => _animationsEnabled);
            btn.Click += (_, _) =>
            {
                flyout.Hide();
                MessageReactionToggleRequested?.Invoke(this, new MessageReactionRequest(message, emoji));
            };
            Grid.SetRow(btn, i / cols);
            Grid.SetColumn(btn, i % cols);
            grid.Children.Add(btn);
        }

        root.Children.Add(grid);

        var customRow = new Grid { ColumnSpacing = 6 };
        customRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        customRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var customBox = new TextBox
        {
            PlaceholderText = LocalizeUi("Custom emoji…", "输入自定义表情…"),
            FontSize = 12,
            MaxLength = 16,
        };
        var sendCustomBtn = new Button
        {
            Content = LocalizeUi("Add", "添加"),
            FontSize = 12,
            Padding = new Thickness(10, 4, 10, 4),
        };

        void SubmitCustomEmoji()
        {
            if (MessageReactionPolicy.IsValidEmojiInput(customBox.Text, out string normalized))
            {
                flyout.Hide();
                MessageReactionToggleRequested?.Invoke(this, new MessageReactionRequest(message, normalized));
            }
            else
            {
                ShowComposerNotice(LocalizeUi("Enter a single emoji reaction.", "请输入单个表情符号。"), isWarning: true);
            }
        }

        sendCustomBtn.Click += (_, _) => SubmitCustomEmoji();
        customBox.KeyDown += (_, args) =>
        {
            if (args.Key == global::Windows.System.VirtualKey.Enter)
            {
                args.Handled = true;
                SubmitCustomEmoji();
            }
        };
        Grid.SetColumn(customBox, 0);
        Grid.SetColumn(sendCustomBtn, 1);
        customRow.Children.Add(customBox);
        customRow.Children.Add(sendCustomBtn);
        root.Children.Add(customRow);

        flyout.Content = root;
        flyout.ShowAt(anchor);
    }

    private MenuFlyout BuildMessageContextMenu(
        ChatMessage message,
        Func<string?>? getSelectedText = null)
    {
        var menu = new MenuFlyout();

        MessageCopyAction initialAction = MessageCopyActionPolicy.Resolve(
            message,
            selectedText: null,
            isChinese: IsChineseUiCulture());

        MenuFlyoutItem? copyItem = null;
        MenuFlyoutSeparator? copySeparator = null;
        MessageCopyAction? openedCopyAction = null;
        bool isMenuOpen = false;

        if (initialAction.Kind != MessageCopyActionKind.None)
        {
            copyItem = new MenuFlyoutItem
            {
                Text = initialAction.Label,
                Icon = new FontIcon { Glyph = "\uE8C8" },
            };
            copyItem.Click += (_, _) =>
            {
                // Always re-read live selection on click; if dismissing the MenuFlyout
                // cleared SelectedText while clicking "Copy Selected Text", retain the
                // exact action resolved during Opening for this popup cycle.
                string? liveSelection = getSelectedText?.Invoke();
                bool isChinese = IsChineseUiCulture();
                MessageCopyAction action = openedCopyAction switch
                {
                    { Kind: MessageCopyActionKind.CopySelectedText } opened =>
                        !string.IsNullOrEmpty(liveSelection)
                            ? MessageCopyActionPolicy.Resolve(message, liveSelection, isChinese)
                            : opened,
                    { Kind: MessageCopyActionKind.CopyMessage } opened => opened,
                    _ => MessageCopyActionPolicy.Resolve(message, liveSelection, isChinese),
                };
                openedCopyAction = null;
                if (action.Kind != MessageCopyActionKind.None)
                {
                    CopyTextToClipboard(action.Text);
                }
            };
            menu.Items.Add(copyItem);

            copySeparator = new MenuFlyoutSeparator();
            menu.Items.Add(copySeparator);
        }

        bool canReactOrReply = MessagePermissionsPolicy.CanReactOrReply(message);
        if (canReactOrReply)
        {
            var reactionSub = new MenuFlyoutSubItem
            {
                Text = LocalizeUi("Add Reaction", "添加表情回应"),
                Icon = new FontIcon { Glyph = "\uE76E" },
            };
            foreach (string emoji in MessageReactionPolicy.QuickEmojis)
            {
                string capturedEmoji = emoji;
                var emojiItem = new MenuFlyoutItem { Text = capturedEmoji };
                emojiItem.Click += (_, _) =>
                    MessageReactionToggleRequested?.Invoke(this, new MessageReactionRequest(message, capturedEmoji));
                reactionSub.Items.Add(emojiItem);
            }

            reactionSub.Items.Add(new MenuFlyoutSeparator());
            var moreEmojiItem = new MenuFlyoutItem
            {
                Text = LocalizeUi("More Emoji…", "更多表情…"),
                Icon = new FontIcon { Glyph = "\uE710" },
            };
            moreEmojiItem.Click += (_, _) =>
                ShowMoreEmojiFlyout(message, GetPreferredInspectorAnchor(message));
            reactionSub.Items.Add(moreEmojiItem);
            menu.Items.Add(reactionSub);

            var replyItem = new MenuFlyoutItem
            {
                Text = LocalizeUi("Reply", "回复"),
                Icon = new FontIcon { Glyph = "\uE97A" },
            };
            replyItem.Click += (_, _) => StartReplying(message);
            menu.Items.Add(replyItem);
        }

        bool isOwnEditable = MessagePermissionsPolicy.CanEdit(message, _localIdentity);
        if (isOwnEditable)
        {
            var editItem = new MenuFlyoutItem
            {
                Text = LocalizeUi("Edit", "编辑"),
                Icon = new FontIcon { Glyph = "\uE70F" },
            };
            editItem.Click += (_, _) => StartEditing(message);
            menu.Items.Add(editItem);
        }

        bool canManage = !IsDirectConversation && CanManageMessagesProvider?.Invoke() == true;
        bool canDelete = MessagePermissionsPolicy.CanDelete(
            message,
            _localIdentity,
            canManageMessages: canManage,
            isDirectConversation: IsDirectConversation);
        if (canDelete)
        {
            var deleteItem = new MenuFlyoutItem
            {
                Text = LocalizeUi("Delete", "删除"),
                Foreground = _destructiveRedBrush,
                Icon = new FontIcon { Glyph = "\uE74D", Foreground = _destructiveRedBrush },
            };
            deleteItem.Click += (_, _) => MessageDeleteRequested?.Invoke(this, message);
            menu.Items.Add(deleteItem);
        }

        if (menu.Items.Count > 0 && (copyItem is null || menu.Items.Count > 2))
        {
            menu.Items.Add(new MenuFlyoutSeparator());
        }

        var item = new MenuFlyoutItem
        {
            Text = ReadReceiptPolicy.FormatReadByMenuLabel(),
            Icon = new FontIcon { Glyph = "\uE716" },
        };
        item.Click += (_, _) =>
        {
            FrameworkElement anchor = GetPreferredInspectorAnchor(message);
            OpenReaderInspector(message, anchor);
        };
        menu.Items.Add(item);

        if (copyItem is not null && copySeparator is not null)
        {
            menu.Opening += (_, _) =>
            {
                isMenuOpen = true;
                string? liveSelection = getSelectedText?.Invoke();
                MessageCopyAction action = MessageCopyActionPolicy.Resolve(
                    message,
                    liveSelection,
                    IsChineseUiCulture());
                openedCopyAction = action;
                if (action.Kind == MessageCopyActionKind.None)
                {
                    copyItem.Visibility = Visibility.Collapsed;
                    copySeparator.Visibility = Visibility.Collapsed;
                }
                else
                {
                    copyItem.Text = action.Label;
                    copyItem.Visibility = Visibility.Visible;
                    copySeparator.Visibility = menu.Items.Count > 2
                        ? Visibility.Visible
                        : Visibility.Collapsed;
                }
            };
            menu.Closed += (_, _) =>
            {
                isMenuOpen = false;
                // Defer clearing so Click handlers dispatched right after Closed still
                // see the action resolved for this popup cycle if dismissal cleared selection.
                if (DispatcherQueue is { } queue)
                {
                    queue.TryEnqueue(() =>
                    {
                        if (!isMenuOpen)
                        {
                            openedCopyAction = null;
                        }
                    });
                }
            };
        }

        return menu;
    }

    private static string? GetSelectedText(UIElement? textElement) => textElement switch
    {
        TextBlock tb => string.IsNullOrEmpty(tb.SelectedText) ? null : tb.SelectedText,
        RichTextBlock rtb => string.IsNullOrEmpty(rtb.SelectedText) ? null : rtb.SelectedText,
        _ => null,
    };

    private void AttachMessageSelectionGuards(UIElement textElement)
    {
        if (textElement is TextBlock tb)
        {
            tb.SelectionChanged += (_, _) => HandleMessageTextSelectionChanged(tb);
            tb.PointerPressed += MessageText_PointerPressed;
        }
        else if (textElement is RichTextBlock rtb)
        {
            rtb.SelectionChanged += (_, _) => HandleMessageTextSelectionChanged(rtb);
            rtb.PointerPressed += MessageText_PointerPressed;
        }
    }

    private void HandleMessageTextSelectionChanged(UIElement source)
    {
        string? selected = GetSelectedText(source);
        if (!string.IsNullOrEmpty(selected))
        {
            UIElement? previous = _activeSelectionTextElement;
            _activeSelectionTextElement = source;
            if (previous is not null && !ReferenceEquals(previous, source))
            {
                ClearTextSelection(previous);
            }
        }
        else if (ReferenceEquals(_activeSelectionTextElement, source))
        {
            _activeSelectionTextElement = null;
        }
    }

    private static void ClearTextSelection(UIElement element)
    {
        try
        {
            if (element is TextBlock { IsLoaded: true, ContentStart: { } tbStart } tb)
            {
                tb.Select(tbStart, tbStart);
            }
            else if (element is RichTextBlock { IsLoaded: true, ContentStart: { } rtbStart } rtb)
            {
                rtb.Select(rtbStart, rtbStart);
            }
        }
        catch
        {
            // Element may already be detached or unloaded during channel switches/reflow.
        }
    }

    private static void MessageText_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        // Stop secondary-button pointer routing from disturbing selection or bubbling to
        // BlankArea_PointerPressed while allowing high-level ContextRequested/ContextFlyout.
        if (sender is UIElement element
            && e.GetCurrentPoint(element).Properties.IsRightButtonPressed)
        {
            e.Handled = true;
        }
    }

    private static void CopyTextToClipboard(string text)
    {
        try
        {
            var package = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
            package.SetText(text);
            global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
        }
        catch
        {
            // Clipboard access can fail in restricted/headless sessions; ignore gracefully.
        }
    }

    private FrameworkElement GetPreferredInspectorAnchor(ChatMessage message)
    {
        if (_latestDeliveryCaptionMessage is not null
            && string.Equals(_latestDeliveryCaptionMessage.Id, message.Id, StringComparison.Ordinal)
            && _latestDeliveryReceiptContainer is { Visibility: Visibility.Visible } latestAnchor)
        {
            return latestAnchor;
        }

        if (_watermarkContainersByMessageId.TryGetValue(message.Id, out ContentControl? wmAnchor)
            && wmAnchor.Visibility == Visibility.Visible)
        {
            return wmAnchor;
        }

        return MessagesListPanel;
    }

    private void ApplyOutgoingReceiptContent(ContentControl host, ChatMessage message, AvatarLoadScope loadScope)
    {
        if (IsDirectConversation)
        {
            PeerReadReceipt? receipt = DirectPeerReceiptProvider?.Invoke(message);
            ulong? msgSeq = message.Seq is > 0 ? (ulong)message.Seq.Value : null;
            bool isRead = ReadReceiptPolicy.IsMessageReadByPeer(receipt, message.Id, msgSeq);
            string sig = isRead && receipt is not null
                ? $"dm:{receipt.Identity}:{receipt.LastReadMessageId}:{receipt.UpdatedAt}:{receipt.DisplayName}:{receipt.HasAvatar}:{receipt.AvatarETag}"
                : "dm:delivered";
            if (string.Equals(_latestDeliverySignature, sig, StringComparison.Ordinal))
            {
                return;
            }

            _latestDeliverySignature = sig;
            if (isRead && receipt is not null)
            {
                string peerId = receipt.Identity?.Trim() ?? DirectPeerIdentity?.Trim() ?? string.Empty;
                string peerName = ReadReceiptPolicy.NonEmptyTrimmed(receipt.DisplayName)
                    ?? DirectPeerDisplayNameProvider?.Invoke(peerId)
                    ?? peerId;
                string label = ReadReceiptPolicy.FormatDirectReceiptLabel(receipt.UpdatedAt);

                var row = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 5,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                row.Children.Add(ReaderAvatarStackHelper.BuildSingleAvatar(
                    userId: peerId,
                    displayName: peerName,
                    size: ReadReceiptUiTokens.MiniAvatarSize,
                    hasAvatar: receipt.HasAvatar,
                    avatarETag: receipt.AvatarETag,
                    ringColor: _canvasRingColor,
                    ringThickness: ReadReceiptUiTokens.MiniAvatarRingWidth,
                    loadAvatarBytesAsync: LoadUserAvatarBytesAsync,
                    loadScope: loadScope));
                row.Children.Add(new TextBlock
                {
                    Text = label,
                    FontSize = 10,
                    FontWeight = FontWeights.Medium,
                    FontFamily = _monoFontFamily,
                    Foreground = _deliveredBrush,
                    VerticalAlignment = VerticalAlignment.Center,
                });

                Button btn = CreateReceiptTriggerButton(message, row, $"{peerName}, {label}", HorizontalAlignment.Right);
                host.Content = btn;
            }
            else
            {
                var deliveredBlock = CreateDeliveredCaption("Delivered");
                _latestDeliveryCaptionTextBlock = deliveredBlock;
                host.Content = CreateReceiptTriggerButton(message, deliveredBlock, "Delivered", HorizontalAlignment.Right);
            }

            host.Visibility = Visibility.Visible;
            return;
        }

        IReadOnlyList<MessageReader> readers = MessageReadersProvider?.Invoke(message) ?? [];
        if (readers.Count > 0)
        {
            string summary = ReadReceiptPolicy.FormatReaderSummary(readers);
            string sig = BuildReadersSignature("ch", readers);
            if (string.Equals(_latestDeliverySignature, sig, StringComparison.Ordinal))
            {
                return;
            }

            _latestDeliverySignature = sig;
            var row = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 5,
                VerticalAlignment = VerticalAlignment.Center,
            };
            row.Children.Add(ReaderAvatarStackHelper.BuildMiniAvatarStack(
                readers: readers,
                ringColor: _canvasRingColor,
                isLightTheme: _isLightTheme,
                loadAvatarBytesAsync: LoadUserAvatarBytesAsync,
                loadScope: loadScope));
            row.Children.Add(new TextBlock
            {
                Text = summary,
                FontSize = 10,
                FontWeight = FontWeights.Medium,
                Foreground = _deliveredBrush,
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            });
            _latestDeliveryCaptionTextBlock = null;
            host.Content = CreateReceiptTriggerButton(message, row, summary, HorizontalAlignment.Right);
            host.Visibility = Visibility.Visible;
            return;
        }

        string fallbackCaption = ReadReceiptCaptionProvider?.Invoke(message) ?? "Delivered";
        string fallbackSig = $"legacy:{fallbackCaption}";
        if (string.Equals(_latestDeliverySignature, fallbackSig, StringComparison.Ordinal))
        {
            return;
        }

        _latestDeliverySignature = fallbackSig;
        TextBlock captionBlock = CreateDeliveredCaption(fallbackCaption);
        _latestDeliveryCaptionTextBlock = captionBlock;
        host.Content = CreateReceiptTriggerButton(message, captionBlock, fallbackCaption, HorizontalAlignment.Right);
        host.Visibility = Visibility.Visible;
    }

    private void ApplyWatermarkStackContent(
        ContentControl host,
        ChatMessage message,
        IReadOnlyList<MessageReader> readers,
        AvatarLoadScope loadScope)
    {
        if (readers.Count == 0)
        {
            _watermarkSignatureByMessageId[message.Id] = string.Empty;
            host.Content = null;
            host.Visibility = Visibility.Collapsed;
            return;
        }

        string sig = BuildReadersSignature("wm", readers);
        if (_watermarkSignatureByMessageId.TryGetValue(message.Id, out string? existingSig)
            && string.Equals(existingSig, sig, StringComparison.Ordinal))
        {
            return;
        }

        _watermarkSignatureByMessageId[message.Id] = sig;
        StackPanel stack = ReaderAvatarStackHelper.BuildMiniAvatarStack(
            readers: readers,
            ringColor: _canvasRingColor,
            isLightTheme: _isLightTheme,
            loadAvatarBytesAsync: LoadUserAvatarBytesAsync,
            loadScope: loadScope);
        string a11y = ReadReceiptPolicy.FormatReaderSummary(readers);
        host.Content = CreateReceiptTriggerButton(message, stack, a11y, host.HorizontalAlignment);
        host.Visibility = Visibility.Visible;
    }

    private Button CreateReceiptTriggerButton(
        ChatMessage message,
        UIElement content,
        string accessibleName,
        HorizontalAlignment alignment)
    {
        var button = new Button
        {
            Padding = new Thickness(4, 2, 4, 2),
            MinWidth = 0,
            MinHeight = 0,
            CornerRadius = new CornerRadius(10),
            Content = content,
            HorizontalAlignment = alignment,
            VerticalAlignment = VerticalAlignment.Center,
        };
        ReaderAvatarStackHelper.ApplyTransparentButtonResources(button, _isLightTheme);
        AutomationProperties.SetName(button, accessibleName);
        AutomationProperties.SetHelpText(button, ReadReceiptPolicy.FormatShowsWhoReadHint());
        ToolTipService.SetToolTip(button, ReadReceiptPolicy.FormatShowsWhoReadHint());
        button.Click += (_, _) => OpenReaderInspector(message, button);
        return button;
    }

    private void OpenReaderInspector(ChatMessage message, FrameworkElement anchor)
    {
        CloseReaderInspector();
        _inspectedMessageId = message.Id;

        var inspector = new MessageReaderInspectorFlyout();
        inspector.UpdateModel(BuildInspectorModel(message), LoadUserAvatarBytesAsync);

        var presenterStyle = new Style(typeof(FlyoutPresenter));
        presenterStyle.Setters.Add(new Setter(PaddingProperty, new Thickness(0)));
        presenterStyle.Setters.Add(new Setter(CornerRadiusProperty, new CornerRadius(10)));
        presenterStyle.Setters.Add(new Setter(MinWidthProperty, ReadReceiptUiTokens.PopoverWidth));
        presenterStyle.Setters.Add(new Setter(MaxWidthProperty, ReadReceiptUiTokens.PopoverWidth));
        presenterStyle.Setters.Add(new Setter(MaxHeightProperty, ReadReceiptUiTokens.PopoverMaxHeight));

        var flyout = new Flyout
        {
            Content = inspector,
            FlyoutPresenterStyle = presenterStyle,
            Placement = FlyoutPlacementMode.BottomEdgeAlignedRight,
        };
        flyout.Closed += (_, _) =>
        {
            inspector.CancelPendingLoads();
            if (ReferenceEquals(_openInspectorFlyout, flyout))
            {
                _openInspectorFlyout = null;
                _openInspectorControl = null;
                _inspectedMessageId = null;
            }
        };

        _openInspectorFlyout = flyout;
        _openInspectorControl = inspector;
        flyout.ShowAt(anchor);
    }

    private void SyncOpenInspectorIfPresent()
    {
        if (_openInspectorFlyout is null || _openInspectorControl is null || _inspectedMessageId is null)
        {
            return;
        }

        if (_messageById.TryGetValue(_inspectedMessageId, out ChatMessage? message))
        {
            _openInspectorControl.UpdateModel(BuildInspectorModel(message), LoadUserAvatarBytesAsync);
        }
        else
        {
            CloseReaderInspector();
        }
    }

    private ReaderInspectorModel BuildInspectorModel(ChatMessage message)
    {
        if (ReaderInspectorModelProvider is not null)
        {
            return ReaderInspectorModelProvider(message);
        }

        return ReaderInspectorModel.Build(
            message,
            isDirectMessage: IsDirectConversation,
            directPeerReceipt: IsDirectConversation ? DirectPeerReceiptProvider?.Invoke(message) : null,
            directPeerDisplayName: IsDirectConversation && !string.IsNullOrEmpty(DirectPeerIdentity)
                ? DirectPeerDisplayNameProvider?.Invoke(DirectPeerIdentity)
                : null,
            localIdentity: _localIdentity);
    }

    private static string BuildReadersSignature(string prefix, IReadOnlyList<MessageReader> readers)
    {
        var sb = new System.Text.StringBuilder(prefix.Length + (readers.Count * 40));
        sb.Append(prefix).Append(':').Append(readers.Count);
        foreach (MessageReader r in readers)
        {
            sb.Append('|').Append(r.Identity)
              .Append(':').Append(r.DisplayName)
              .Append(':').Append(r.HasAvatar?.ToString() ?? "u")
              .Append(':').Append(r.AvatarETag ?? string.Empty)
              .Append(':').Append(r.ReadAt ?? string.Empty);
        }

        return sb.ToString();
    }

    private TextBlock CreateDeliveredCaption(string caption = "Delivered") => new()
    {
        Text = caption,
        FontSize = 10,
        FontWeight = FontWeights.Medium,
        Foreground = _deliveredBrush,
        HorizontalAlignment = HorizontalAlignment.Right,
    };

    private StackPanel CreateSendingCaption()
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 1, IMessageBubbleMetrics.TailWidth + 4, 0),
        };
        panel.Children.Add(new ProgressRing
        {
            Width = 10,
            Height = 10,
            IsActive = true,
            Foreground = _deliveredBrush,
        });
        panel.Children.Add(new TextBlock
        {
            Text = "Sending…",
            FontSize = 10,
            Foreground = _deliveredBrush,
            VerticalAlignment = VerticalAlignment.Center,
        });
        return panel;
    }

    private StackPanel CreateFailedCaption(string messageId, string? errorReason)
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 1, IMessageBubbleMetrics.TailWidth + 4, 0),
        };
        panel.Children.Add(new FontIcon
        {
            Glyph = "\uE7BA",
            FontSize = 10,
            Foreground = _failedCaptionBrush,
            VerticalAlignment = VerticalAlignment.Center,
        });
        panel.Children.Add(new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(errorReason) ? "Not sent" : errorReason.Trim(),
            FontSize = 10,
            Foreground = _failedCaptionBrush,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var retryBtn = new HyperlinkButton
        {
            Content = "Retry",
            FontSize = 10,
            Padding = new Thickness(2, 0, 2, 0),
            MinHeight = 16,
            Foreground = _failedCaptionBrush,
            VerticalAlignment = VerticalAlignment.Center,
        };
        retryBtn.Click += (_, _) => RetryMessageRequested?.Invoke(this, messageId);
        panel.Children.Add(retryBtn);
        return panel;
    }

    private Border CreateSystemCapsule(ChatMessage message, string timestampLabel)
    {
        var contentGrid = new Grid { ColumnSpacing = 10 };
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
            MaxWidth = SystemCaptionMaxWidth,
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(13, 5, 13, 5),
            Margin = new Thickness(0, 6, 0, 6),
            Background = _systemCapsuleBg,
            BorderBrush = _systemCapsuleBorder,
            BorderThickness = new Thickness(1),
            Child = contentGrid,
        };
    }

    private static string BuildSenderGroupId(ChatMessage message)
    {
        string key = !string.IsNullOrEmpty(message.Id)
            ? message.Id
            : !string.IsNullOrEmpty(message.ClientMsgId)
                ? message.ClientMsgId
                : message.SentAt.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture);
        return $"grp-{key}-{message.SenderIdentity}";
    }

    private string BuildStickyHeaderSignature(ChatMessage message, bool isLocal)
    {
        string displayName = string.IsNullOrWhiteSpace(message.SenderDisplayName)
            ? message.SenderIdentity
            : message.SenderDisplayName;
        return string.Create(
            CultureInfo.InvariantCulture,
            $"{(_isLightTheme ? 1 : 0)}|{(isLocal ? 1 : 0)}|{(message.IsDirectMessage ? 1 : 0)}|{message.ChannelId}|{message.SenderIdentity}|{displayName}");
    }

    private static void RestoreInlineHeaderVisibility(Button header)
    {
        header.Opacity = 1.0;
        header.IsHitTestVisible = true;
        AutomationProperties.SetAccessibilityView(
            header,
            Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Control);
    }

    private void ClearStickySenderHeader()
    {
        if (_hiddenInlineHeaderElement is not null)
        {
            RestoreInlineHeaderVisibility(_hiddenInlineHeaderElement);
            _hiddenInlineHeaderElement = null;
        }

        _activeStickyGroupId = null;
        _activeStickyHeaderSignature = null;
        _activeStickyRoundedOffsetY = double.NaN;
        _activeStickyHeaderButton = null;
        StickySenderHeaderContentHost.Children.Clear();
        StickySenderHeaderTransform.Y = 0.0;
        StickySenderHeaderHost.Visibility = Visibility.Collapsed;
    }

    private void StickySenderHeaderHost_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateStickySenderHeaderClip();
    }

    private void UpdateStickySenderHeaderClip()
    {
        double width = StickySenderHeaderHost.ActualWidth;
        double height = StickySenderHeaderHost.ActualHeight;
        if (!double.IsFinite(width) || !double.IsFinite(height) || width <= 0.0 || height <= 0.0)
        {
            _stickySenderHeaderClip.Rect = new global::Windows.Foundation.Rect(0, 0, 0, 0);
            return;
        }

        _stickySenderHeaderClip.Rect = new global::Windows.Foundation.Rect(0, 0, width, height);
    }

    private void MessagesScrollViewer_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateJumpToLatestVisual();
        UpdateStickySenderHeader();
    }

    private void UpdateStickySenderHeader()
    {
        if (_messages.Count == 0
            || _renderedEntries.Count == 0
            || MessagesListPanel.Visibility != Visibility.Visible
            || MessagesListPanel.Opacity < 1.0
            || MessagesScrollViewer.XamlRoot is null
            || MessagesScrollViewer.ActualHeight <= 0.0)
        {
            ClearStickySenderHeader();
            return;
        }

        var candidates = new List<StickySenderHeaderGroup>();
        var groupEntries = new Dictionary<string, RenderedMessageEntry>(StringComparer.Ordinal);
        for (int i = 0; i < _renderedEntries.Count; i++)
        {
            RenderedMessageEntry startEntry = _renderedEntries[i];
            Button? headerElem = startEntry.SenderHeaderElement;
            if (headerElem is null || headerElem.ActualHeight <= 0.0 || headerElem.XamlRoot is null)
            {
                continue;
            }

            string groupId = startEntry.GroupId ?? BuildSenderGroupId(startEntry.Snapshot.Message);
            startEntry.GroupId = groupId;

            int endIndex = i;
            while (endIndex + 1 < _renderedEntries.Count)
            {
                RenderedMessageEntry nextEntry = _renderedEntries[endIndex + 1];
                if (nextEntry.Snapshot.Message.IsSystem
                    || nextEntry.Snapshot.Position is not (BubbleGroupPosition.Middle or BubbleGroupPosition.Last))
                {
                    break;
                }

                endIndex++;
            }

            try
            {
                GeneralTransform headerTransform = headerElem.TransformToVisual(MessagesScrollViewer);
                double groupMinY = headerTransform.TransformPoint(new global::Windows.Foundation.Point(0, 0)).Y;
                double headerHeight = headerElem.ActualHeight;
                if (groupMinY > StickySenderHeaderTopInset)
                {
                    break;
                }

                double groupMaxY = groupMinY + headerHeight;
                UIElement? lastRow = _renderedEntries[endIndex].RowElement;
                if (lastRow is FrameworkElement lastRowFe && lastRowFe.ActualHeight > 0.0 && lastRowFe.XamlRoot is not null)
                {
                    GeneralTransform rowTransform = lastRowFe.TransformToVisual(MessagesScrollViewer);
                    double rowBottomY = rowTransform.TransformPoint(new global::Windows.Foundation.Point(0, 0)).Y + lastRowFe.ActualHeight;
                    if (double.IsFinite(rowBottomY) && rowBottomY > groupMaxY)
                    {
                        groupMaxY = rowBottomY;
                    }
                }

                candidates.Add(new StickySenderHeaderGroup(groupId, groupMinY, groupMaxY, headerHeight));
                groupEntries[groupId] = startEntry;
            }
            catch (Exception)
            {
                continue;
            }

            i = endIndex;
        }

        StickySenderHeaderState? resolved = StickySenderHeaderCalculator.Compute(candidates, StickySenderHeaderTopInset);
        if (resolved is not StickySenderHeaderState state
            || !groupEntries.TryGetValue(state.ActiveGroupId, out RenderedMessageEntry? activeEntry)
            || activeEntry.SenderHeaderElement is null)
        {
            ClearStickySenderHeader();
            return;
        }

        double roundedOffsetY = StickySenderHeaderCalculator.RoundOffsetPixels(state.OffsetY);
        ChatMessage activeMessage = activeEntry.Snapshot.Message;
        bool activeIsLocal = activeEntry.Snapshot.IsLocal;
        string signature = BuildStickyHeaderSignature(activeMessage, activeIsLocal);

        bool isGroupHandoff = !string.Equals(_activeStickyGroupId, state.ActiveGroupId, StringComparison.Ordinal);
        bool needsRebuild = _activeStickyHeaderButton is null
            || isGroupHandoff
            || !string.Equals(_activeStickyHeaderSignature, signature, StringComparison.Ordinal);

        if (needsRebuild)
        {
            Button floatingHeader = CreateSenderHeader(activeMessage, activeIsLocal, isElevated: true);
            StickySenderHeaderContentHost.Children.Clear();
            StickySenderHeaderContentHost.Children.Add(floatingHeader);
            if (isGroupHandoff)
            {
                // Crossfade only on sticky group handoff; keep live scroll pushOffset strictly un-animated.
                UiMotionHelper.PlayCrossfade(floatingHeader, _animationsEnabled, UiMotionTokenKind.StateCrossfade);
            }

            _activeStickyHeaderButton = floatingHeader;
            _activeStickyGroupId = state.ActiveGroupId;
            _activeStickyHeaderSignature = signature;
            _activeStickyRoundedOffsetY = double.NaN;
        }

        if (!ReferenceEquals(_hiddenInlineHeaderElement, activeEntry.SenderHeaderElement))
        {
            if (_hiddenInlineHeaderElement is not null)
            {
                RestoreInlineHeaderVisibility(_hiddenInlineHeaderElement);
            }

            _hiddenInlineHeaderElement = activeEntry.SenderHeaderElement;
            _hiddenInlineHeaderElement.Opacity = 0.0;
            _hiddenInlineHeaderElement.IsHitTestVisible = false;
            AutomationProperties.SetAccessibilityView(
                _hiddenInlineHeaderElement,
                Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Raw);
        }

        if (StickySenderHeaderHost.Visibility != Visibility.Visible)
        {
            StickySenderHeaderHost.Visibility = Visibility.Visible;
            UpdateStickySenderHeaderClip();
        }

        if (!_activeStickyRoundedOffsetY.Equals(roundedOffsetY))
        {
            StickySenderHeaderTransform.Y = roundedOffsetY;
            _activeStickyRoundedOffsetY = roundedOffsetY;
        }
    }

    private Button CreateSenderHeader(ChatMessage message, bool isLocal, bool isElevated = false)
    {
        const double SenderPillHeight = 30.0; // 24 px avatar plus a 3 px inset, as on macOS.
        const double borderThickness = ConcentricSenderPillMath.DefaultBorderThickness; // 0.0 (borderless per sticky-sender-headers §5)
        string displayName = string.IsNullOrWhiteSpace(message.SenderDisplayName)
            ? message.SenderIdentity
            : message.SenderDisplayName;
        string initial = WorkspaceFormatting.GetAvatarInitial(message.SenderDisplayName, message.SenderIdentity);

        ConcentricSenderPillMetrics metrics = ConcentricSenderPillMath.Compute(
            contentHeight: SenderPillHeight,
            uniformInset: ConcentricSenderPillMath.DefaultUniformInset,
            borderThickness: borderThickness,
            trailingPadding: ConcentricSenderPillMath.DefaultTrailingPadding);
        (double padLeft, double padTop, double padRight, double padBottom) =
            ConcentricSenderPillMath.GetPaddingTuple(metrics, isLocal, borderThickness);

        var avatar = new Border
        {
            Width = metrics.AvatarDiameter,
            Height = metrics.AvatarDiameter,
            CornerRadius = new CornerRadius(metrics.AvatarRadius),
            Background = _avatarBg,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = initial,
                FontSize = 12,
                FontWeight = FontWeights.Bold,
                Foreground = _whiteBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };

        var nameText = new TextBlock
        {
            Text = displayName,
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            Foreground = isLocal ? _localSenderBrush : _primaryTextBrush,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var headerContent = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };

        // Timestamp-free sender ID pill per docs/ui-reference/sticky-sender-headers/README.md §5
        // (centered 15-minute time separators and left-swipe/hover per-message timestamps remain intact).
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

        // Borderless elevated sticky pill with translucent backing and Light-mode-only subtle shadow.
        var pill = new Border
        {
            MinHeight = metrics.OuterHeight,
            CornerRadius = new CornerRadius(metrics.CornerRadius),
            Padding = new Thickness(padLeft, padTop, padRight, padBottom),
            Background = isElevated ? _stickySenderPillBg : _senderPillBg,
            BorderBrush = _transparentBrush,
            BorderThickness = new Thickness(borderThickness),
            Child = headerContent,
        };
        if (isElevated && _isLightTheme)
        {
            pill.Shadow = new ThemeShadow();
            pill.Translation = new System.Numerics.Vector3(0.0f, 0.0f, 8.0f);
        }

        var senderMenu = new MenuFlyout();
        var dmItem = new MenuFlyoutItem
        {
            Text = "Direct Message",
            Icon = new FontIcon { Glyph = "\uE8BD" },
            IsEnabled = !isLocal && !string.IsNullOrWhiteSpace(message.SenderIdentity),
        };
        dmItem.Click += (_, _) =>
        {
            if (!isLocal && !string.IsNullOrWhiteSpace(message.SenderIdentity))
            {
                DirectMessageRequested?.Invoke(this, message.SenderIdentity);
            }
        };
        senderMenu.Items.Add(dmItem);
        pill.ContextFlyout = senderMenu;

        // Grow the capsule and avatar with the text (font scaling). Never size them from the measured capsule:
        // at 150% display scale, pixel rounding makes it slightly taller than its parts, so each layout pass
        // would grow the avatar again until WinUI stops the app with a LayoutCycleException.
        void FitToText()
        {
            ConcentricSenderPillMetrics scaled = ConcentricSenderPillMath.Compute(
                contentHeight: ConcentricSenderPillMath.HeightForText(
                    nameText.ActualHeight, SenderPillHeight),
                uniformInset: ConcentricSenderPillMath.DefaultUniformInset,
                borderThickness: borderThickness,
                trailingPadding: ConcentricSenderPillMath.DefaultTrailingPadding);
            if (Math.Abs(avatar.Width - scaled.AvatarDiameter) > 0.25)
            {
                pill.MinHeight = scaled.OuterHeight;
                pill.CornerRadius = new CornerRadius(scaled.CornerRadius);
                avatar.Width = scaled.AvatarDiameter;
                avatar.Height = scaled.AvatarDiameter;
                avatar.CornerRadius = new CornerRadius(scaled.AvatarRadius);
            }
        }

        nameText.SizeChanged += (_, _) => FitToText();

        var headerButton = new Button
        {
            HorizontalAlignment = isLocal ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Margin = isElevated ? new Thickness(0) : new Thickness(0, 6, 0, 4),
            Padding = new Thickness(0),
            MinWidth = 0,
            MinHeight = 0,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(metrics.CornerRadius),
            FontFamily = FontFamily,
            Content = pill,
        };
        ReaderAvatarStackHelper.ApplyTransparentButtonResources(headerButton, _isLightTheme);
        AutomationProperties.SetName(headerButton, $"View profile for {displayName}");
        ToolTipService.SetToolTip(headerButton, $"View {displayName}'s profile & audio settings");
        string senderIdentity = message.SenderIdentity;
        headerButton.Click += (_, _) =>
            SenderProfileRequested?.Invoke(
                this,
                new SenderProfileRequestedEventArgs(senderIdentity, displayName, headerButton));

        return headerButton;
    }

    /// <summary>Special bubble colors, or null for the shared incoming and outgoing surfaces.</summary>
    private (SolidColorBrush Background, SolidColorBrush Border)? ResolveBubbleTint(
        bool isFriend = false,
        bool isPrivateMessage = false,
        bool isFailed = false)
    {
        if (isFailed)
        {
            return (_failedBubbleBg, _failedBubbleBorder);
        }

        if (isPrivateMessage)
        {
            return (_pmBubbleBg, _pmBubbleBorder);
        }

        if (isFriend)
        {
            return (_friendBubbleBg, _friendBubbleBorder);
        }

        return null;
    }

    private void UpdateTypingIndicatorVisual()
    {
        bool hasRich = _typingParticipants.Count > 0;
        bool hasLegacy = _typingUsers.Count > 0;
        if (!hasRich && !hasLegacy)
        {
            StopTypingAnimation();
            ReleaseTypingLoadScope();
            _typingAvatarSignature = null;
            _isTypingIndicatorShown = false;
            UiMotionHelper.AnimateVisibility(
                TypingIndicatorContainer,
                visible: false,
                UiMotionTokenKind.StateCrossfade,
                _animationsEnabled,
                initialScale: UiMotionTokens.TypingIndicatorScale,
                renderTransformOrigin: new global::Windows.Foundation.Point(0.0, 1.0),
                onExitCompleted: () =>
                {
                    if (!_isTypingIndicatorShown)
                    {
                        TypingAvatarStackPanel.Children.Clear();
                        TypingAvatarStackPanel.Visibility = Visibility.Collapsed;
                        TypingSummaryTextBlock.Text = string.Empty;
                    }
                });
            return;
        }

        _isTypingIndicatorShown = true;
        UiMotionHelper.AnimateVisibility(
            TypingIndicatorContainer,
            visible: true,
            UiMotionTokenKind.StateCrossfade,
            _animationsEnabled,
            initialScale: UiMotionTokens.TypingIndicatorScale,
            renderTransformOrigin: new global::Windows.Foundation.Point(0.0, 1.0));
        string summary = hasRich
            ? TypingSummaryFormatter.Format(_typingParticipants)
            : TypingSummaryFormatter.Format(_typingUsers);
        TypingSummaryTextBlock.Text = summary;
        AutomationProperties.SetName(TypingIndicatorContainer, summary);

        if (hasRich)
        {
            TypingAvatarSlice slice = TypingSummaryFormatter.SliceAvatars(_typingParticipants);
            string signature = BuildTypingAvatarSignature(slice.Visible);
            if (!string.Equals(_typingAvatarSignature, signature, StringComparison.Ordinal))
            {
                _typingAvatarSignature = signature;
                RebuildTypingAvatarStack(slice.Visible);
            }

            TypingAvatarStackPanel.Visibility = slice.Visible.Count > 0
                ? Visibility.Visible
                : Visibility.Collapsed;
        }
        else
        {
            ReleaseTypingLoadScope();
            _typingAvatarSignature = null;
            TypingAvatarStackPanel.Children.Clear();
            TypingAvatarStackPanel.Visibility = Visibility.Collapsed;
        }

        if (!_animationsEnabled)
        {
            StopTypingAnimation();
            TypingDot1.Opacity = IMessageBubbleMetrics.TypingReducedMotionOpacity;
            TypingDot2.Opacity = IMessageBubbleMetrics.TypingReducedMotionOpacity;
            TypingDot3.Opacity = IMessageBubbleMetrics.TypingReducedMotionOpacity;
            TypingDot1Transform.Y = 0;
            TypingDot2Transform.Y = 0;
            TypingDot3Transform.Y = 0;
            return;
        }

        StartTypingAnimation();
    }

    private string BuildTypingAvatarSignature(IReadOnlyList<TypingParticipant> visible)
    {
        var sb = new System.Text.StringBuilder();
        sb.Append(_isLightTheme ? 'L' : 'D').Append('|');
        foreach (TypingParticipant p in visible)
        {
            sb.Append(p.Identity).Append(':')
              .Append(p.DisplayName).Append(':')
              .Append(p.HasAvatar == false ? '0' : (p.HasAvatar == true ? '1' : '?')).Append(':')
              .Append(p.AvatarETag ?? string.Empty).Append(';');
        }

        return sb.ToString();
    }

    private void RebuildTypingAvatarStack(IReadOnlyList<TypingParticipant> visible)
    {
        TypingAvatarStackPanel.Children.Clear();
        if (visible.Count == 0)
        {
            ReleaseTypingLoadScope();
            return;
        }

        AvatarLoadScope scope = ResetTypingLoadScope();
        for (int i = 0; i < visible.Count; i++)
        {
            TypingParticipant participant = visible[i];
            Func<string, string?, CancellationToken, Task<byte[]?>>? avatarLoader =
                participant.HasAvatar == false ? null : LoadUserAvatarBytesAsync;

            Grid avatar = ReaderAvatarStackHelper.BuildSingleAvatar(
                userId: participant.Identity,
                displayName: participant.DisplayName,
                size: TypingUiTokens.MiniAvatarSize,
                hasAvatar: participant.HasAvatar,
                avatarETag: participant.AvatarETag,
                ringColor: _canvasRingColor,
                ringThickness: TypingUiTokens.MiniAvatarRingWidth,
                loadAvatarBytesAsync: avatarLoader,
                loadScope: scope);
            if (i > 0)
            {
                avatar.Margin = new Thickness(TypingUiTokens.MiniAvatarOverlap, 0, 0, 0);
            }

            Canvas.SetZIndex(avatar, visible.Count - i);
            TypingAvatarStackPanel.Children.Add(avatar);
        }
    }

    private void StartTypingAnimation()
    {
        if (_typingStoryboard is not null)
        {
            return;
        }

        var sb = new Storyboard { RepeatBehavior = RepeatBehavior.Forever };
        TimeSpan halfCycle = TimeSpan.FromSeconds(IMessageBubbleMetrics.TypingDotCycleDurationSeconds * 0.5);
        var easing = new SineEase { EasingMode = EasingMode.EaseInOut };

        (UIElement Dot, TranslateTransform Transform, int Index)[] dots =
        [
            (TypingDot1, TypingDot1Transform, 0),
            (TypingDot2, TypingDot2Transform, 1),
            (TypingDot3, TypingDot3Transform, 2),
        ];

        foreach ((UIElement dot, TranslateTransform transform, int idx) in dots)
        {
            TimeSpan delay = TimeSpan.FromSeconds(idx * IMessageBubbleMetrics.TypingDotStaggerSeconds);

            var moveY = new DoubleAnimation
            {
                From = 0.0,
                To = IMessageBubbleMetrics.TypingDotWaveOffset,
                Duration = halfCycle,
                BeginTime = delay,
                AutoReverse = true,
                EasingFunction = easing,
            };
            Storyboard.SetTarget(moveY, transform);
            Storyboard.SetTargetProperty(moveY, "Y");
            sb.Children.Add(moveY);

            var pulseOpacity = new DoubleAnimation
            {
                From = 0.36,
                To = 0.90,
                Duration = halfCycle,
                BeginTime = delay,
                AutoReverse = true,
                EasingFunction = easing,
            };
            Storyboard.SetTarget(pulseOpacity, dot);
            Storyboard.SetTargetProperty(pulseOpacity, "Opacity");
            sb.Children.Add(pulseOpacity);
        }

        _typingStoryboard = sb;
        sb.Begin();
    }

    private void StopTypingAnimation()
    {
        Storyboard? sb = _typingStoryboard;
        _typingStoryboard = null;
        if (sb is not null)
        {
            sb.Stop();
        }
    }

    /// <summary>Resolves the owner-scoped live viewport-clipped frame entry for an attachment.</summary>
    public QuickLookFrameEntry? ResolveQuickLookFrame(string attachmentId) =>
        _quickLookFrameStore.ResolveEntry(attachmentId);

    private QuickLookSourceRect? ResolveMessagesScrollViewportRect()
    {
        try
        {
            if (MessagesScrollViewer.XamlRoot is null
                || MessagesScrollViewer.ActualWidth <= 0
                || MessagesScrollViewer.ActualHeight <= 0)
            {
                return null;
            }

            GeneralTransform transform = MessagesScrollViewer.TransformToVisual(null);
            global::Windows.Foundation.Rect bounds = transform.TransformBounds(
                new global::Windows.Foundation.Rect(0, 0, MessagesScrollViewer.ActualWidth, MessagesScrollViewer.ActualHeight));
            return new QuickLookSourceRect(bounds.X, bounds.Y, bounds.Width, bounds.Height);
        }
        catch
        {
            return null;
        }
    }

    private void PhotoStack_GalleryRequested(object? sender, PhotoStackGalleryEventArgs e)
    {
        AttachmentGalleryRequested?.Invoke(
            this,
            new AttachmentGalleryRequest(
                e.AttachmentIds,
                e.InitialIndex,
                e.OriginBounds,
                e.OriginElement,
                e.OriginFillsBounds,
                _quickLookFrameStore.ResolveEntry));
    }

    private void PhotoStack_MediaFocusChanged(object? sender, bool isFocused)
    {
        if (sender is not PhotoStackControl stack)
        {
            return;
        }

        bool wasFocused = _focusedPhotoStacks.Count > 0;
        if (isFocused)
        {
            _focusedPhotoStacks.Add(stack);
        }
        else
        {
            _focusedPhotoStacks.Remove(stack);
        }

        bool nowFocused = _focusedPhotoStacks.Count > 0;
        if (wasFocused != nowFocused)
        {
            MediaFocusChanged?.Invoke(this, nowFocused);
        }
    }

    private void PhotoStack_DragActiveChanged(object? sender, bool isDragging)
    {
        if (sender is not PhotoStackControl stack)
        {
            return;
        }

        if (isDragging)
        {
            _draggingPhotoStacks.Add(stack);
            ResetTimelineSwipePeek();
        }
        else
        {
            _draggingPhotoStacks.Remove(stack);
        }
    }

    private void PhotoStack_InteractionLockChanged(object? sender, bool isLocked)
    {
        if (sender is not PhotoStackControl stack)
        {
            return;
        }

        if (isLocked)
        {
            _hoveredPhotoStacks.Add(stack);
            ResetTimelineSwipePeek();
        }
        else
        {
            _hoveredPhotoStacks.Remove(stack);
        }
    }

    private void PhotoStack_PrefetchRequested(object? sender, string attachmentId)
    {
        PrefetchAttachmentOriginalRequested?.Invoke(this, attachmentId);
    }

    private void PhotoStack_RetryOriginalRequested(object? sender, string attachmentId)
    {
        RetryAttachmentOriginalRequested?.Invoke(this, attachmentId);
    }

    private void PhotoStack_EnqueueOriginalRequested(object? sender, string attachmentId)
    {
        EnqueueAttachmentOriginalRequested?.Invoke(this, attachmentId);
    }

    private void MessagesScrollViewer_ManipulationStarted(object sender, ManipulationStartedRoutedEventArgs e)
    {
        DependencyObject? source = e.OriginalSource as DependencyObject;
        _activeDragSwipeAllowed = PhotoStackGestureArbiter.LatchStartPointSwipeAllowed(
            existingLatch: null,
            isPointerInsidePhotoStack: _hoveredPhotoStacks.Count > 0,
            isDraggingPhotoStack: _draggingPhotoStacks.Count > 0,
            isStartLocationInsidePhotoStack: IsElementInsidePhotoStack(source),
            isTextSelectionActive: IsElementInsideSelectableText(source));
        if (_activeDragSwipeAllowed == false)
        {
            ResetTimelineSwipePeek();
        }
    }

    private void MessagesScrollViewer_ManipulationDelta(object sender, ManipulationDeltaRoutedEventArgs e)
    {
        bool allowed = PhotoStackGestureArbiter.LatchStartPointSwipeAllowed(
            existingLatch: _activeDragSwipeAllowed,
            isPointerInsidePhotoStack: _hoveredPhotoStacks.Count > 0,
            isDraggingPhotoStack: _draggingPhotoStacks.Count > 0,
            isStartLocationInsidePhotoStack: IsElementInsidePhotoStack(e.OriginalSource as DependencyObject),
            isTextSelectionActive: IsElementInsideSelectableText(e.OriginalSource as DependencyObject));
        _activeDragSwipeAllowed = allowed;

        if (!allowed)
        {
            ResetTimelineSwipePeek();
            return;
        }

        _timelineSwipeOffsetX = PhotoStackGestureArbiter.ClampTimestampPeekOffset(
            _timelineSwipeOffsetX + e.Delta.Translation.X);
        ApplyTimelineSwipePeek(_timelineSwipeOffsetX);
    }

    private void MessagesScrollViewer_ManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        _activeDragSwipeAllowed = null;
        ResetTimelineSwipePeek();
    }

    private static DependencyObject? SafeGetVisualParent(DependencyObject? node)
    {
        if (node is not UIElement)
        {
            return null;
        }

        try
        {
            return VisualTreeHelper.GetParent(node);
        }
        catch (ArgumentException)
        {
            return null;
        }
    }

    private static bool IsElementInsideSelectableText(DependencyObject? source)
    {
        DependencyObject? current = source;
        while (current is not null)
        {
            if (current is TextElement)
            {
                return true;
            }

            if (current is RichTextBlock rtb && (rtb.IsTextSelectionEnabled || !string.IsNullOrEmpty(rtb.SelectedText)))
            {
                return true;
            }

            if (current is TextBlock tb && tb.IsTextSelectionEnabled)
            {
                return true;
            }

            current = SafeGetVisualParent(current);
        }

        return false;
    }

    private void ApplyTimelineSwipePeek(double offsetX)
    {
        foreach (TranslateTransform t in _swipeTimestampTransforms)
        {
            t.X = offsetX * 0.25;
        }
    }

    private void ResetTimelineSwipePeek()
    {
        if (_timelineSwipeOffsetX == 0.0)
        {
            return;
        }

        _timelineSwipeOffsetX = 0.0;
        ApplyTimelineSwipePeek(0.0);
    }

    private static bool IsElementInsidePhotoStack(DependencyObject? source)
    {
        DependencyObject? current = source;
        while (current is not null)
        {
            if (current is PhotoStackControl)
            {
                return true;
            }

            current = SafeGetVisualParent(current);
        }

        return false;
    }

    private void BlankArea_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (XamlRoot is null)
        {
            return;
        }

        bool isComposerFocused = ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), ComposerTextBox);
        if (!isComposerFocused)
        {
            return;
        }

        DependencyObject? current = e.OriginalSource as DependencyObject;
        bool insideInput = false;
        bool insideInteractive = false;
        bool hasSelection = false;

        while (current is not null)
        {
            if (current is TextBox or PasswordBox)
            {
                insideInput = true;
                break;
            }

            if (current is ButtonBase or ScrollBar or FlyoutPresenter or PhotoStackControl or HyperlinkButton)
            {
                insideInteractive = true;
                break;
            }

            if (current is TextElement)
            {
                insideInteractive = true;
                break;
            }

            if (current is RichTextBlock rtb && (rtb.IsTextSelectionEnabled || !string.IsNullOrEmpty(rtb.SelectedText)))
            {
                insideInteractive = true;
                hasSelection = !string.IsNullOrEmpty(rtb.SelectedText);
                break;
            }

            if (current is TextBlock tb && tb.IsTextSelectionEnabled)
            {
                insideInteractive = true;
                hasSelection = !string.IsNullOrEmpty(tb.SelectedText);
                break;
            }

            current = SafeGetVisualParent(current);
        }

        if (QuickLookKeyboardGuard.ShouldClearFocusOnBlankPointer(insideInput, insideInteractive, hasSelection))
        {
            FocusSink.Focus(FocusState.Programmatic);
        }
    }

    private bool IsLocalMessage(ChatMessage message) =>
        !string.IsNullOrWhiteSpace(_localIdentity) &&
        string.Equals(message.SenderIdentity, _localIdentity, StringComparison.Ordinal);

    private void UpdateEmptyStateVisuals()
    {
        bool hasMessages = _messages.Count > 0;
        EmptyStatePanel.Visibility = hasMessages ? Visibility.Collapsed : Visibility.Visible;
        MessagesListPanel.Visibility = hasMessages ? Visibility.Visible : Visibility.Collapsed;
        MessagesEdgeOverlay.HasContent = hasMessages;
        MessagesEdgeOverlay.Refresh();
        if (!hasMessages)
        {
            ClearStickySenderHeader();
        }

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
        bool canAttach = _isConnected && _pendingAttachments.Count < AttachmentUploadLimits.MaxAttachmentsPerMessage;
        PlusSendImageMenuItem.IsEnabled = canAttach;
        PlusSendFileMenuItem.IsEnabled = canAttach;
        PlusGoLiveMenuItem.IsEnabled = _isConnected;

        if (!string.IsNullOrWhiteSpace(_placeholderOverride))
        {
            ComposerTextBox.PlaceholderText = _placeholderOverride;
        }
        else
        {
            ComposerTextBox.PlaceholderText = ComposerLayoutHelper.FormatPlaceholder(_isConnected, _channelName);
        }

        UpdateSendButtonEnabled();
    }

    private void UpdateSendButtonEnabled()
    {
        bool shouldShow = ComposerLayoutHelper.ShouldShowInlineSendButton(
            ComposerTextBox.Text,
            _pendingAttachments.Count);
        bool hasText = !string.IsNullOrWhiteSpace(ComposerTextBox.Text);
        AttachmentUploadTarget? currentTarget = CaptureCurrentUploadTarget();
        bool hasReadyAttachments = _pendingAttachments.Any(p =>
            p.State == PendingAttachmentState.Ready
            && p.Uploaded is not null
            && currentTarget is { } activeTarget
            && p.Target.Matches(activeTarget));
        bool hasInFlight = _pendingAttachments.Any(p => p.State is PendingAttachmentState.Compressing or PendingAttachmentState.Uploading);
        bool editingHasAttachments = _editingMessage?.AttachmentIds is { Count: > 0 };
        bool enabled = _isConnected && !hasInFlight && (hasText || hasReadyAttachments || editingHasAttachments);

        SendButton.IsEnabled = enabled;
        SendButtonSurface.Fill = enabled ? _sendEnabledBg : _composerDisabledButtonBg;
        SendButtonSurface.Stroke = enabled ? _sendEnabledBorder : _composerDisabledButtonBorder;
        SendButtonIcon.Foreground = enabled ? _whiteBrush : _tertiaryTextBrush;

        double trailing = ComposerLayoutHelper.GetFieldTrailingPadding(shouldShow);
        ComposerInputRow.Padding = new Thickness(ComposerLayoutHelper.TrailingInsetWhenHidden, 0, trailing, 0);

        if (shouldShow != _sendButtonShown)
        {
            _sendButtonShown = shouldShow;
            AnimateSendButtonVisibility(shouldShow);
        }

        bool canAttach = _isConnected && _pendingAttachments.Count < AttachmentUploadLimits.MaxAttachmentsPerMessage;
        PlusSendImageMenuItem.IsEnabled = canAttach;
        PlusSendFileMenuItem.IsEnabled = canAttach;
        PlusGoLiveMenuItem.IsEnabled = _isConnected;
    }

    private void AnimateSendButtonVisibility(bool visible)
    {
        if (visible)
        {
            SendButton.Visibility = Visibility.Visible;
        }

        if (!_animationsEnabled)
        {
            SendButton.Opacity = visible ? 1.0 : 0.0;
            SendButtonScaleTransform.ScaleX = visible ? 1.0 : 0.72;
            SendButtonScaleTransform.ScaleY = visible ? 1.0 : 0.72;
            if (!visible)
            {
                SendButton.Visibility = Visibility.Collapsed;
            }

            return;
        }

        var sb = new Storyboard();
        var duration = TimeSpan.FromMilliseconds(visible ? 220 : 140);
        var ease = new CubicEase { EasingMode = visible ? EasingMode.EaseOut : EasingMode.EaseIn };

        var fade = new DoubleAnimation { To = visible ? 1.0 : 0.0, Duration = duration, EasingFunction = ease };
        Storyboard.SetTarget(fade, SendButton);
        Storyboard.SetTargetProperty(fade, "Opacity");
        sb.Children.Add(fade);

        double targetScale = visible ? 1.0 : 0.72;
        var sx = new DoubleAnimation { To = targetScale, Duration = duration, EasingFunction = ease };
        Storyboard.SetTarget(sx, SendButtonScaleTransform);
        Storyboard.SetTargetProperty(sx, "ScaleX");
        sb.Children.Add(sx);

        var sy = new DoubleAnimation { To = targetScale, Duration = duration, EasingFunction = ease };
        Storyboard.SetTarget(sy, SendButtonScaleTransform);
        Storyboard.SetTargetProperty(sy, "ScaleY");
        sb.Children.Add(sy);

        if (!visible)
        {
            sb.Completed += (_, _) =>
            {
                if (!_sendButtonShown)
                {
                    SendButton.Visibility = Visibility.Collapsed;
                }
            };
        }

        sb.Begin();
    }

    private void UpdateJumpToLatestVisual()
    {
        double scrollable = MessagesScrollViewer.ScrollableHeight;
        double extent = MessagesScrollViewer.ExtentHeight;
        double viewport = MessagesScrollViewer.ViewportHeight;
        bool contentFits = !double.IsFinite(scrollable)
            || scrollable <= TimelineScrollPolicy.ContentFitsTolerance
            || (viewport > 0.0 && extent <= viewport + TimelineScrollPolicy.ContentFitsTolerance);
        double distanceFromBottom = TimelineScrollPolicy.ComputeDistanceFromBottom(
            scrollable,
            MessagesScrollViewer.VerticalOffset,
            extent,
            viewport);

        TimelineScrollBottomState state = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: distanceFromBottom,
            messageCount: _messages.Count,
            currentlyShowingButton: _isJumpToLatestShown,
            contentFitsInViewport: contentFits,
            isProgrammaticJumpToBottom: _isScrollingToBottom || _pendingScrollToBottom);

        _isAtBottom = state.IsLockedToBottom;
        if (_isAtBottom)
        {
            _unreadCount = 0;
        }

        bool shouldShow = state.ShowsJumpToBottom;
        if (shouldShow != _isJumpToLatestShown)
        {
            _isJumpToLatestShown = shouldShow;
            UiMotionHelper.AnimateVisibility(
                JumpToLatestHost,
                visible: shouldShow,
                UiMotionTokenKind.FloatingControlAppear,
                _animationsEnabled,
                edge: BannerSlideEdge.Bottom,
                initialScale: UiMotionTokens.FloatingControlScale,
                renderTransformOrigin: new global::Windows.Foundation.Point(0.5, 1.0));
        }

        if (!shouldShow)
        {
            if (_isUnreadBadgeShown)
            {
                _isUnreadBadgeShown = false;
                _lastUnreadBadgeCount = 0;
                UiMotionHelper.AnimateVisibility(
                    UnreadCountBadge,
                    visible: false,
                    UiMotionTokenKind.BadgePop,
                    animationsEnabled: false);
            }

            return;
        }

        bool hasUnread = _unreadCount > 0;
        if (hasUnread)
        {
            UnreadCountText.Text = UnreadBadgeFormatter.FormatBadgeText(_unreadCount);
            (double padX, double minSize) = MumboAccentPalette.GetUnreadBadgeMetrics(_unreadCount);
            UnreadCountBadge.MinWidth = minSize;
            UnreadCountBadge.MinHeight = minSize;
            UnreadCountBadge.Padding = new Thickness(padX, 0, padX, 0);
        }

        if (hasUnread != _isUnreadBadgeShown)
        {
            _isUnreadBadgeShown = hasUnread;
            UiMotionHelper.AnimateVisibility(
                UnreadCountBadge,
                visible: hasUnread,
                UiMotionTokenKind.BadgePop,
                _animationsEnabled,
                initialScale: 0.72,
                renderTransformOrigin: new global::Windows.Foundation.Point(0.5, 0.5));
        }
        else if (hasUnread && _unreadCount != _lastUnreadBadgeCount)
        {
            UiMotionHelper.PlayBadgePop(UnreadCountBadge, _animationsEnabled, fromScale: 0.84);
            UiMotionHelper.PlayCrossfade(
                UnreadCountText,
                _animationsEnabled,
                UiMotionTokenKind.BadgePop,
                fromOpacity: 0.45,
                toOpacity: 1.0);
        }

        _lastUnreadBadgeCount = hasUnread ? _unreadCount : 0;
    }

    private void StartProgrammaticScrollSettleTimer()
    {
        if (_programmaticScrollSettleTimer is null && DispatcherQueue is not null)
        {
            _programmaticScrollSettleTimer = DispatcherQueue.CreateTimer();
            _programmaticScrollSettleTimer.IsRepeating = false;
            _programmaticScrollSettleTimer.Tick += ProgrammaticScrollSettleTimer_Tick;
        }

        if (_programmaticScrollSettleTimer is not null)
        {
            _programmaticScrollSettleTimer.Stop();
            _programmaticScrollSettleTimer.Interval = TimeSpan.FromMilliseconds(TimelineScrollPolicy.ProgrammaticJumpSettleTimeoutMs);
            _programmaticScrollSettleTimer.Start();
        }
    }

    private void ProgrammaticScrollSettleTimer_Tick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args)
    {
        _isScrollingToBottom = false;
        UpdateJumpToLatestVisual();
    }

    private void MessagesListPanel_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (_pendingScrollToBottom)
        {
            ApplyPendingScrollToBottom(_scrollAnchorGeneration);
        }
        else
        {
            UpdateJumpToLatestVisual();
            UpdateStickySenderHeader();
        }
    }

    private void ScrollToBottomInitial()
    {
        int gen = ++_scrollAnchorGeneration;
        _pendingScrollToBottom = true;
        _pendingScrollDisableAnimation = true;
        MessagesListPanel.Opacity = 0.0;
        if (DispatcherQueue is { } queue)
        {
            queue.TryEnqueue(
                Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
                () => ApplyPendingScrollToBottom(gen));
        }
        else
        {
            ApplyPendingScrollToBottom(gen);
        }
    }

    private void ScrollToBottom(bool disableAnimation)
    {
        int gen = ++_scrollAnchorGeneration;
        _pendingScrollToBottom = true;
        _pendingScrollDisableAnimation = disableAnimation;
        if (DispatcherQueue is { } queue)
        {
            queue.TryEnqueue(
                Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
                () => ApplyPendingScrollToBottom(gen));
        }
        else
        {
            ApplyPendingScrollToBottom(gen);
        }
    }

    private void ApplyPendingScrollToBottom(int expectedGeneration)
    {
        if (_scrollAnchorGeneration != expectedGeneration)
        {
            return;
        }

        _pendingScrollToBottom = false;
        _programmaticJumpLastDistance = TimelineScrollPolicy.ComputeDistanceFromBottom(
            MessagesScrollViewer.ScrollableHeight,
            MessagesScrollViewer.VerticalOffset,
            MessagesScrollViewer.ExtentHeight,
            MessagesScrollViewer.ViewportHeight);
        bool scrollStarted = MessagesScrollViewer.ChangeView(
            null,
            MessagesScrollViewer.ScrollableHeight,
            null,
            disableAnimation: _pendingScrollDisableAnimation);
        _isScrollingToBottom = scrollStarted && !_pendingScrollDisableAnimation;
        if (_isScrollingToBottom)
        {
            StartProgrammaticScrollSettleTimer();
        }
        else
        {
            _programmaticScrollSettleTimer?.Stop();
        }

        MessagesListPanel.Opacity = 1.0;
        _isAtBottom = true;
        _unreadCount = 0;
        UpdateJumpToLatestVisual();
        MessagesEdgeOverlay.Refresh();
        UpdateStickySenderHeader();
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
        if (_editingMessage is { } editingTarget)
        {
            var editKnownIds = new HashSet<string>(_selectedMentionIdentities, StringComparer.Ordinal);
            if (editingTarget.MentionIdentities is { Count: > 0 } existingMentions)
            {
                foreach (string id in existingMentions)
                {
                    if (!string.IsNullOrWhiteSpace(id))
                    {
                        editKnownIds.Add(id.Trim());
                    }
                }
            }

            if (MentionCandidatesProvider is not null)
            {
                foreach (MentionCandidate c in MentionCandidatesProvider())
                {
                    if (!c.IsAll && !string.IsNullOrWhiteSpace(c.Identity))
                    {
                        editKnownIds.Add(c.Identity.Trim());
                    }
                }
            }

            (IReadOnlyList<string>? editMentionIds, bool editMentionAll) = MentionTokenizer.ExtractMentions(
                trimmed,
                editKnownIds,
                isDirectMessage: IsDirectConversation);
            if (IsDirectConversation)
            {
                editMentionAll = false;
            }
            else if (_selectedMentionAll && editMentionAll)
            {
                editMentionAll = true;
            }

            bool mentionsUnchanged = ComposerQuickEditResolver.MentionsEqual(editingTarget.MentionIdentities, editMentionIds)
                && (IsDirectConversation || editingTarget.MentionAll == editMentionAll);
            if (ComposerQuickEditResolver.IsNoOpEdit(editingTarget, trimmed) && mentionsUnchanged)
            {
                CancelEditing(restoreFocus: true);
                return;
            }

            if (string.IsNullOrEmpty(trimmed) && (editingTarget.AttachmentIds is null || editingTarget.AttachmentIds.Count == 0))
            {
                FeedbackRequested?.Invoke(
                    this,
                    new ComposerFeedbackEventArgs(
                        LocalizeUi("Cannot save empty edit", "无法保存空消息"),
                        LocalizeUi("Message text cannot be empty unless it has attachments.", "没有附件时消息内容不能为空。"),
                        IsWarning: true));
                return;
            }

            IReadOnlyList<string>? patchMentions = mentionsUnchanged
                ? null
                : (editMentionIds ?? Array.Empty<string>());
            bool? patchMentionAll = IsDirectConversation
                ? null
                : (editingTarget.MentionAll == editMentionAll ? null : editMentionAll);

            var editRequest = new MessageEditSubmitRequest(
                MessageId: editingTarget.Id,
                Body: trimmed,
                IsDirect: IsDirectConversation,
                PeerIdentity: IsDirectConversation ? DirectPeerIdentity : null,
                ChannelId: IsDirectConversation ? null : ActiveChannelId,
                MentionIdentities: patchMentions,
                MentionAll: patchMentionAll);

            CancelEditing(restoreFocus: true);
            MessageEditSubmitted?.Invoke(this, editRequest);
            return;
        }

        AttachmentUploadTarget? currentTarget = CaptureCurrentUploadTarget();
        bool hasMismatchedReady = false;
        var readyIds = new List<string>();
        foreach (PendingAttachmentItem item in _pendingAttachments)
        {
            if (item.State != PendingAttachmentState.Ready || item.Uploaded is null)
            {
                continue;
            }

            if (currentTarget is { } activeTarget && item.Target.Matches(activeTarget))
            {
                readyIds.Add(item.Uploaded.Id);
            }
            else
            {
                hasMismatchedReady = true;
            }
        }

        if (hasMismatchedReady)
        {
            RaiseAttachmentFeedback(
                "Attachment target changed",
                "An image was uploaded for a different conversation and was not sent.",
                isWarning: true);
            if (readyIds.Count == 0 && string.IsNullOrEmpty(trimmed))
            {
                return;
            }
        }

        if (string.IsNullOrEmpty(trimmed) && readyIds.Count == 0)
        {
            return;
        }

        _typingEmitter?.OnMessageSent();

        if (MessageWithAttachmentsSubmitted is not null)
        {
            var knownIds = new HashSet<string>(_selectedMentionIdentities, StringComparer.Ordinal);
            if (MentionCandidatesProvider is not null)
            {
                foreach (MentionCandidate c in MentionCandidatesProvider())
                {
                    if (!c.IsAll && !string.IsNullOrWhiteSpace(c.Identity))
                    {
                        knownIds.Add(c.Identity.Trim());
                    }
                }
            }

            (IReadOnlyList<string>? mentionIds, bool mentionAll) = MentionTokenizer.ExtractMentions(
                trimmed,
                knownIds,
                isDirectMessage: IsDirectConversation);
            if (IsDirectConversation)
            {
                mentionAll = false;
            }
            else if (_selectedMentionAll && mentionAll)
            {
                mentionAll = true;
            }

            string? replyToId = _replyingMessage?.Id;
            if (_replyingMessage is not null)
            {
                CancelReplying(restoreFocus: false);
            }

            MessageWithAttachmentsSubmitted.Invoke(
                this,
                new MessageSubmitRequest(trimmed, readyIds, mentionIds, mentionAll, replyToId));
        }
        else if (!string.IsNullOrEmpty(trimmed))
        {
            MessageSubmitted?.Invoke(this, trimmed);
            ClearComposer();
        }
    }

    private void RaiseAttachmentFeedback(string title, string message, bool isWarning)
    {
        ShowComposerNotice(message, isWarning: isWarning);
        FeedbackRequested?.Invoke(this, new ComposerFeedbackEventArgs(title, message, IsWarning: isWarning));
    }

    private AttachmentUploadTarget? CaptureCurrentUploadTarget()
    {
        if (IsDirectConversation)
        {
            string? peer = ReadReceiptPolicy.NonEmptyTrimmed(DirectPeerIdentity);
            return peer is null ? null : AttachmentUploadTarget.ForDirect(peer);
        }

        string? channelId = ReadReceiptPolicy.NonEmptyTrimmed(_activeChannelId);
        return channelId is null ? null : AttachmentUploadTarget.ForChannel(channelId);
    }

    private bool IsUploadTargetCurrent(AttachmentUploadTarget target) =>
        target.IsValid
        && CaptureCurrentUploadTarget() is { } current
        && current.Matches(target);

    private async void AttachImageButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_isConnected)
        {
            RaiseAttachmentFeedback(
                "Cannot attach image",
                "Join a channel before attaching images.",
                isWarning: true);
            return;
        }

        if (_pendingAttachments.Count >= AttachmentUploadLimits.MaxAttachmentsPerMessage)
        {
            RaiseAttachmentFeedback(
                "Attachment limit reached",
                $"You can attach up to {AttachmentUploadLimits.MaxAttachmentsPerMessage} images per message.",
                isWarning: true);
            return;
        }

        nint hwnd = WindowHandleProvider?.Invoke() ?? 0;
        if (hwnd == 0)
        {
            RaiseAttachmentFeedback(
                "Cannot open image picker",
                "The window handle is unavailable. Please try again or paste an image.",
                isWarning: false);
            return;
        }

        AttachmentUploadTarget? target = CaptureCurrentUploadTarget();
        if (target is null)
        {
            RaiseAttachmentFeedback(
                "Cannot attach image",
                "Select an active channel or direct message before attaching images.",
                isWarning: true);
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
                if (!IsUploadTargetCurrent(target.Value))
                {
                    return;
                }

                await EnqueueStorageFilesAsync(files, target.Value);
            }
        }
        catch (OperationCanceledException)
        {
            // User dismissed the picker.
        }
        catch (Exception ex)
        {
            RaiseAttachmentFeedback(
                "Could not open image picker",
                MumboSessionStore.FormatAttachmentUploadFailureMessage(ex, "Unable to open the image picker."),
                isWarning: false);
        }
    }

    private async void PlusSendFileMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (!_isConnected)
        {
            RaiseAttachmentFeedback(
                "Cannot attach file",
                "Join a channel before attaching images.",
                isWarning: true);
            return;
        }

        if (_pendingAttachments.Count >= AttachmentUploadLimits.MaxAttachmentsPerMessage)
        {
            RaiseAttachmentFeedback(
                "Attachment limit reached",
                $"You can attach up to {AttachmentUploadLimits.MaxAttachmentsPerMessage} images per message.",
                isWarning: true);
            return;
        }

        nint hwnd = WindowHandleProvider?.Invoke() ?? 0;
        if (hwnd == 0)
        {
            RaiseAttachmentFeedback(
                "Cannot open file picker",
                "The window handle is unavailable. Please try again or paste an image.",
                isWarning: false);
            return;
        }

        AttachmentUploadTarget? target = CaptureCurrentUploadTarget();
        if (target is null)
        {
            RaiseAttachmentFeedback(
                "Cannot attach file",
                "Select an active channel or direct message before attaching images.",
                isWarning: true);
            return;
        }

        try
        {
            var picker = new global::Windows.Storage.Pickers.FileOpenPicker
            {
                ViewMode = global::Windows.Storage.Pickers.PickerViewMode.List,
                SuggestedStartLocation = global::Windows.Storage.Pickers.PickerLocationId.DocumentsLibrary,
            };
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, hwnd);

            IReadOnlyList<global::Windows.Storage.StorageFile>? files = await picker.PickMultipleFilesAsync();
            if (files is not { Count: > 0 } || !IsUploadTargetCurrent(target.Value))
            {
                return;
            }

            var supportedImages = new List<global::Windows.Storage.StorageFile>();
            int unsupportedCount = 0;
            foreach (global::Windows.Storage.StorageFile file in files)
            {
                if (ClipboardPasteRouter.IsAllowedImageFileName(file.Name))
                {
                    supportedImages.Add(file);
                }
                else
                {
                    unsupportedCount++;
                }
            }

            if (unsupportedCount > 0)
            {
                RaiseAttachmentFeedback(
                    "Unsupported file type",
                    "Only PNG, JPEG, GIF, and WebP image files are currently supported for upload.",
                    isWarning: false);
            }

            if (supportedImages.Count > 0)
            {
                await EnqueueStorageFilesAsync(supportedImages, target.Value);
            }
        }
        catch (OperationCanceledException)
        {
            // User dismissed the picker.
        }
        catch (Exception ex)
        {
            RaiseAttachmentFeedback(
                "Could not open file picker",
                MumboSessionStore.FormatAttachmentUploadFailureMessage(ex, "Unable to open the file picker."),
                isWarning: false);
        }
    }

    private void PlusGoLiveMenuItem_Click(object sender, RoutedEventArgs e) =>
        GoLiveRequested?.Invoke(this, EventArgs.Empty);

    private void PlusStreamsMenuItem_Click(object sender, RoutedEventArgs e) =>
        WatchLiveRequested?.Invoke(this, EventArgs.Empty);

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
        if (!_isConnected)
        {
            RaiseAttachmentFeedback(
                "Cannot attach image",
                "Join a channel before dropping images.",
                isWarning: true);
            return;
        }

        if (!e.DataView.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems))
        {
            RaiseAttachmentFeedback(
                "Cannot attach dropped item",
                "Only PNG, JPEG, GIF, and WebP image files are supported.",
                isWarning: true);
            return;
        }

        AttachmentUploadTarget? target = CaptureCurrentUploadTarget();
        if (target is null)
        {
            RaiseAttachmentFeedback(
                "Cannot attach image",
                "Select an active channel or direct message before attaching images.",
                isWarning: true);
            return;
        }

        DragOperationDeferral deferral = e.GetDeferral();
        try
        {
            IReadOnlyList<global::Windows.Storage.IStorageItem> items = await e.DataView.GetStorageItemsAsync();
            if (!IsUploadTargetCurrent(target.Value))
            {
                return;
            }

            var files = items.OfType<global::Windows.Storage.StorageFile>().ToList();
            if (files.Count == 0)
            {
                RaiseAttachmentFeedback(
                    "Cannot attach dropped item",
                    "Only PNG, JPEG, GIF, and WebP image files are supported.",
                    isWarning: true);
                return;
            }

            await EnqueueStorageFilesAsync(files, target.Value);
        }
        catch (OperationCanceledException)
        {
            // Drop operation cancelled.
        }
        catch (Exception ex)
        {
            RaiseAttachmentFeedback(
                "Could not read dropped image",
                MumboSessionStore.FormatAttachmentUploadFailureMessage(ex, "The dropped file could not be read."),
                isWarning: false);
        }
        finally
        {
            deferral.Complete();
        }
    }

    private async Task HandleClipboardPasteAsync(
        global::Windows.ApplicationModel.DataTransfer.DataPackageView content,
        bool hasBitmap,
        bool hasStorageItems,
        bool hasText)
    {
        AttachmentUploadTarget? target = CaptureCurrentUploadTarget();
        try
        {
            IReadOnlyList<global::Windows.Storage.StorageFile>? storageFiles = null;
            IReadOnlyList<string>? storageNames = null;
            if (hasStorageItems)
            {
                IReadOnlyList<global::Windows.Storage.IStorageItem> items = await content.GetStorageItemsAsync();
                storageFiles = items.OfType<global::Windows.Storage.StorageFile>().ToList();
                storageNames = storageFiles.Select(f => f.Name).ToList();
            }

            ClipboardPasteDecision decision = ClipboardPasteRouter.DecidePaste(
                isConnected: _isConnected,
                hasBitmap: hasBitmap,
                hasStorageItems: hasStorageItems,
                storageFileNames: storageNames,
                hasText: hasText,
                currentAttachmentCount: _pendingAttachments.Count,
                maxAttachments: AttachmentUploadLimits.MaxAttachmentsPerMessage);

            switch (decision)
            {
                case ClipboardPasteDecision.AttachBitmap:
                {
                    if (target is null)
                    {
                        RaiseAttachmentFeedback(
                            "Cannot paste image",
                            "Select an active channel or direct message before pasting images.",
                            isWarning: true);
                        break;
                    }

                    global::Windows.Storage.Streams.RandomAccessStreamReference bitmapRef = await content.GetBitmapAsync();
                    using global::Windows.Storage.Streams.IRandomAccessStreamWithContentType stream = await bitmapRef.OpenReadAsync();
                    byte[] bytes = await ReadStreamBoundedAsync(stream, MaxRawFileBytes);
                    if (!IsUploadTargetCurrent(target.Value))
                    {
                        break;
                    }

                    if (bytes.Length == 0)
                    {
                        RaiseAttachmentFeedback(
                            "Cannot paste image",
                            "The clipboard image was empty.",
                            isWarning: false);
                        break;
                    }

                    EnqueuePendingImage(bytes, $"paste-{DateTimeOffset.Now:yyyyMMdd-HHmmss}.png", target.Value);
                    break;
                }

                case ClipboardPasteDecision.AttachImageFiles:
                    if (target is null)
                    {
                        RaiseAttachmentFeedback(
                            "Cannot paste image",
                            "Select an active channel or direct message before pasting images.",
                            isWarning: true);
                        break;
                    }

                    if (storageFiles is { Count: > 0 } && IsUploadTargetCurrent(target.Value))
                    {
                        await EnqueueStorageFilesAsync(storageFiles, target.Value);
                    }

                    break;

                case ClipboardPasteDecision.RejectDisconnected:
                    RaiseAttachmentFeedback(
                        "Cannot paste image",
                        "Join a channel before pasting images.",
                        isWarning: true);
                    break;

                case ClipboardPasteDecision.RejectOverLimit:
                    RaiseAttachmentFeedback(
                        "Attachment limit reached",
                        $"You can attach up to {AttachmentUploadLimits.MaxAttachmentsPerMessage} images per message.",
                        isWarning: true);
                    break;

                case ClipboardPasteDecision.RejectNoSupportedImage:
                    RaiseAttachmentFeedback(
                        "Unsupported file type",
                        "Only PNG, JPEG, GIF, and WebP image files are supported.",
                        isWarning: false);
                    break;

                case ClipboardPasteDecision.PasteTextNormally:
                    if (hasText)
                    {
                        string text = await content.GetTextAsync();
                        InsertTextAtComposerCursor(text);
                    }

                    break;
            }
        }
        catch (FileSizeLimitExceededException)
        {
            RaiseAttachmentFeedback(
                "Image too large",
                $"The clipboard image exceeds the {AttachmentUploadLimits.FormatFileSize(MaxRawFileBytes)} local size limit.",
                isWarning: false);
        }
        catch (OperationCanceledException)
        {
            // Paste cancelled.
        }
        catch (Exception ex)
        {
            RaiseAttachmentFeedback(
                "Could not paste image",
                MumboSessionStore.FormatAttachmentUploadFailureMessage(ex, "The clipboard image could not be read."),
                isWarning: false);
        }
    }

    private void InsertTextAtComposerCursor(string? text)
    {
        if (string.IsNullOrEmpty(text) || !ComposerTextBox.IsEnabled)
        {
            return;
        }

        string existing = ComposerTextBox.Text ?? string.Empty;
        int start = Math.Clamp(ComposerTextBox.SelectionStart, 0, existing.Length);
        int length = Math.Clamp(ComposerTextBox.SelectionLength, 0, existing.Length - start);
        string updated = existing.Remove(start, length).Insert(start, text);
        ComposerTextBox.Text = updated;
        ComposerTextBox.SelectionStart = start + text.Length;
        ComposerTextBox.SelectionLength = 0;
        UpdateSendButtonEnabled();
    }

    private async Task EnqueueStorageFilesAsync(
        IReadOnlyList<global::Windows.Storage.StorageFile> files,
        AttachmentUploadTarget expectedTarget)
    {
        if (!IsUploadTargetCurrent(expectedTarget))
        {
            return;
        }

        int remaining = AttachmentUploadLimits.MaxAttachmentsPerMessage - _pendingAttachments.Count;
        if (remaining <= 0)
        {
            RaiseAttachmentFeedback(
                "Attachment limit reached",
                $"You can attach up to {AttachmentUploadLimits.MaxAttachmentsPerMessage} images per message.",
                isWarning: true);
            return;
        }

        int unsupportedCount = 0;
        int oversizedCount = 0;
        int unreadableCount = 0;
        int emptyCount = 0;

        foreach (global::Windows.Storage.StorageFile file in files)
        {
            if (!IsUploadTargetCurrent(expectedTarget))
            {
                return;
            }

            if (remaining <= 0)
            {
                RaiseAttachmentFeedback(
                    "Attachment limit reached",
                    $"Only the first {AttachmentUploadLimits.MaxAttachmentsPerMessage} images were attached.",
                    isWarning: true);
                break;
            }

            if (!ClipboardPasteRouter.IsAllowedImageFileName(file.Name))
            {
                unsupportedCount++;
                continue;
            }

            try
            {
                using global::Windows.Storage.Streams.IRandomAccessStreamWithContentType stream = await file.OpenReadAsync();
                byte[] bytes = await ReadStreamBoundedAsync(stream, MaxRawFileBytes);
                if (!IsUploadTargetCurrent(expectedTarget))
                {
                    return;
                }

                if (bytes.Length == 0)
                {
                    emptyCount++;
                    continue;
                }

                EnqueuePendingImage(bytes, file.Name, expectedTarget);
                remaining--;
            }
            catch (FileSizeLimitExceededException)
            {
                oversizedCount++;
            }
            catch (Exception)
            {
                // Never expose local file paths or raw filenames in error feedback.
                unreadableCount++;
            }
        }

        if (unsupportedCount > 0)
        {
            RaiseAttachmentFeedback(
                "Unsupported file type",
                "Only PNG, JPEG, GIF, and WebP image files are supported.",
                isWarning: false);
        }

        if (oversizedCount > 0)
        {
            RaiseAttachmentFeedback(
                "Image too large",
                $"Skipped {oversizedCount} {(oversizedCount == 1 ? "image that exceeds" : "images that exceed")} the {AttachmentUploadLimits.FormatFileSize(MaxRawFileBytes)} local size limit.",
                isWarning: false);
        }

        if (unreadableCount > 0)
        {
            RaiseAttachmentFeedback(
                "Could not read image",
                $"Skipped {unreadableCount} unreadable {(unreadableCount == 1 ? "file" : "files")}. Check file permissions and try again.",
                isWarning: false);
        }

        if (emptyCount > 0)
        {
            RaiseAttachmentFeedback(
                "Empty image file",
                $"Skipped {emptyCount} empty {(emptyCount == 1 ? "file" : "files")}.",
                isWarning: false);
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
                throw new FileSizeLimitExceededException();
            }

            output.Write(buffer, 0, read);
        }

        return output.ToArray();
    }

    private void EnqueuePendingImage(byte[] rawBytes, string fileName, AttachmentUploadTarget target)
    {
        if (!target.IsValid || !IsUploadTargetCurrent(target))
        {
            return;
        }

        if (_pendingAttachments.Count >= AttachmentUploadLimits.MaxAttachmentsPerMessage)
        {
            RaiseAttachmentFeedback(
                "Attachment limit reached",
                $"You can attach up to {AttachmentUploadLimits.MaxAttachmentsPerMessage} images per message.",
                isWarning: true);
            return;
        }

        var item = new PendingAttachmentItem
        {
            RawBytes = rawBytes,
            FileName = string.IsNullOrWhiteSpace(fileName) ? "image.jpg" : fileName,
            Target = target,
            State = PendingAttachmentState.Compressing,
        };

        _pendingAttachments.Add(item);
        RebuildPendingAttachmentsStrip();
        UpdateSendButtonEnabled();
        _ = ProcessPendingAttachmentAsync(item);
    }

    private async Task ProcessPendingAttachmentAsync(PendingAttachmentItem item)
    {
        if (!IsUploadTargetCurrent(item.Target))
        {
            RemovePendingAttachment(item);
            RaiseAttachmentFeedback(
                "Attachment target changed",
                "The conversation changed before this image could be uploaded.",
                isWarning: true);
            return;
        }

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
            if (cts.IsCancellationRequested || !_pendingAttachments.Contains(item) || !IsUploadTargetCurrent(item.Target))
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

            Func<byte[], string, string, AttachmentUploadTarget, CancellationToken, Task<AttachmentResponse>>? uploader = UploadAttachmentAsync;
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
                item.Target,
                cts.Token);
            if (cts.IsCancellationRequested || !_pendingAttachments.Contains(item) || !IsUploadTargetCurrent(item.Target))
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
            if (cts.IsCancellationRequested || !_pendingAttachments.Contains(item) || !IsUploadTargetCurrent(item.Target))
            {
                return;
            }

            string reason = MumboSessionStore.FormatAttachmentUploadFailureMessage(ex, "Image upload failed.");
            item.State = PendingAttachmentState.Failed;
            item.ErrorMessage = reason;
            RaiseAttachmentFeedback("Image upload failed", reason, isWarning: false);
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
            _animatedPendingTileIds.Clear();
            _isPendingStripShown = false;
            UiMotionHelper.AnimateVisibility(
                PendingAttachmentsStrip,
                visible: false,
                UiMotionTokenKind.BannerSlide,
                _animationsEnabled,
                edge: BannerSlideEdge.Top);
            PendingAttachmentsDivider.Visibility = Visibility.Collapsed;
            PendingStripEdgeOverlay.HasContent = false;
            return;
        }

        if (!_isPendingStripShown)
        {
            _isPendingStripShown = true;
            UiMotionHelper.AnimateVisibility(
                PendingAttachmentsStrip,
                visible: true,
                UiMotionTokenKind.BannerSlide,
                _animationsEnabled,
                edge: BannerSlideEdge.Top);
        }

        PendingAttachmentsDivider.Visibility = Visibility.Visible;
        PendingStripEdgeOverlay.HasContent = true;
        foreach (PendingAttachmentItem item in _pendingAttachments)
        {
            Grid tile = CreatePendingThumbnailTile(item);
            if (_animatedPendingTileIds.Add(item.LocalId))
            {
                UiMotionHelper.PlayBadgePop(
                    tile,
                    _animationsEnabled,
                    fromScale: UiMotionTokens.AttachmentTileScale,
                    animateOpacity: true);
            }

            PendingAttachmentsPanel.Children.Add(tile);
            if (item.State == PendingAttachmentState.Failed)
            {
                PendingAttachmentsPanel.Children.Add(CreatePendingErrorCaption(item));
            }
        }

        PendingStripEdgeOverlay.Refresh();
    }

    private Border CreatePendingErrorCaption(PendingAttachmentItem item)
    {
        string reason = string.IsNullOrWhiteSpace(item.ErrorMessage)
            ? "Image upload failed."
            : item.ErrorMessage;
        return new Border
        {
            MaxWidth = 220,
            Padding = new Thickness(8, 5, 8, 5),
            CornerRadius = new CornerRadius(8),
            Background = _failedBubbleBg,
            BorderBrush = _failedBubbleBorder,
            BorderThickness = new Thickness(1),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = reason,
                FontSize = 11,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                MaxLines = 3,
                Foreground = _failedCaptionBrush,
            },
        };
    }

    private Grid CreatePendingThumbnailTile(PendingAttachmentItem item)
    {
        (double tileWidth, double tileHeight) = item.Thumbnail is { PixelWidth: > 0, PixelHeight: > 0 } thumb
            ? ComputeFittedImageSize(thumb.PixelWidth, thumb.PixelHeight, PendingThumbMaxWidth, PendingThumbMaxHeight)
            : (PendingThumbMaxHeight, PendingThumbMaxHeight);

        var tileGrid = new Grid
        {
            Width = Math.Max(PendingThumbMinTapDimension, tileWidth),
            Height = Math.Max(PendingThumbMinTapDimension, tileHeight),
            MaxWidth = PendingThumbMaxWidth,
            MaxHeight = PendingThumbMaxHeight,
        };

        var thumbBorder = new Border
        {
            Width = tileWidth,
            Height = tileHeight,
            MinWidth = PendingThumbMinTapDimension,
            MinHeight = PendingThumbMinTapDimension,
            MaxWidth = PendingThumbMaxWidth,
            MaxHeight = PendingThumbMaxHeight,
            CornerRadius = new CornerRadius(PendingThumbCornerRadius),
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
                Stretch = Stretch.Uniform,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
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
            var retryContent = new StackPanel
            {
                Spacing = 2,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            retryContent.Children.Add(new FontIcon
            {
                Glyph = "\uE72C",
                FontSize = 14,
                Foreground = _whiteBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            retryContent.Children.Add(new TextBlock
            {
                Text = "Retry",
                FontSize = 9,
                FontWeight = FontWeights.SemiBold,
                Foreground = _whiteBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            var retryButton = new Button
            {
                Padding = new Thickness(0),
                BorderThickness = new Thickness(0),
                Background = _failedOverlayBg,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                Content = retryContent,
            };
            string tooltipReason = string.IsNullOrWhiteSpace(item.ErrorMessage)
                ? "Image upload failed."
                : item.ErrorMessage;
            ToolTipService.SetToolTip(retryButton, $"{tooltipReason} Click to retry.");
            AutomationProperties.SetName(retryButton, $"Retry attachment upload. {tooltipReason}");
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
        CancelPendingHoverTimestamp();
        double distanceFromBottom = TimelineScrollPolicy.ComputeDistanceFromBottom(
            MessagesScrollViewer.ScrollableHeight,
            MessagesScrollViewer.VerticalOffset,
            MessagesScrollViewer.ExtentHeight,
            MessagesScrollViewer.ViewportHeight);

        if (_isScrollingToBottom)
        {
            if (distanceFromBottom <= TimelineScrollPolicy.HideDistanceThreshold
                || !e.IsIntermediate
                || distanceFromBottom > _programmaticJumpLastDistance + 8.0)
            {
                _isScrollingToBottom = false;
                _programmaticScrollSettleTimer?.Stop();
            }
            else
            {
                _programmaticJumpLastDistance = distanceFromBottom;
            }
        }

        if (e.IsIntermediate && distanceFromBottom > TimelineScrollPolicy.BottomLockThreshold && MessagesListPanel.Opacity >= 1.0)
        {
            _pendingScrollToBottom = false;
        }

        UpdateJumpToLatestVisual();
        MessagesEdgeOverlay.Refresh();
        UpdateStickySenderHeader();
        RestartAutoFoldTimer();
    }

    private void JumpToLatestButton_Click(object sender, RoutedEventArgs e)
    {
        _unreadCount = 0;
        ScrollToBottom(disableAnimation: !_animationsEnabled);
        UpdateJumpToLatestVisual();
    }

    private void ComposerTextBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        UpdateSendButtonEnabled();
        UpdateMentionAutocomplete();
        EnsureTypingEmitter().OnTextChanged(GetCurrentTypingTarget(), ComposerTextBox.Text);
    }

    private void ComposerTextBox_GotFocus(object sender, RoutedEventArgs e) =>
        ComposerFocusRing.Visibility = Visibility.Visible;

    private void ComposerTextBox_LostFocus(object sender, RoutedEventArgs e)
    {
        ComposerFocusRing.Visibility = Visibility.Collapsed;
        _typingEmitter?.OnLostFocus();
    }

    private void ComposerTextBox_TextCompositionStarted(TextBox sender, TextCompositionStartedEventArgs args)
    {
        _isImeComposing = true;
    }

    private void ComposerTextBox_TextCompositionEnded(TextBox sender, TextCompositionEndedEventArgs args)
    {
        _isImeComposing = false;
    }

    private void EditBannerCancelButton_Click(object sender, RoutedEventArgs e)
    {
        CancelEditing(restoreFocus: true);
    }

    private void ReplyBannerCancelButton_Click(object sender, RoutedEventArgs e)
    {
        CancelReplying(restoreFocus: true);
    }

    /// <summary>Enters reply mode targeting <paramref name="message"/>, opens the reply banner, and focuses composer.</summary>
    public void StartReplying(ChatMessage message)
    {
        if (!MessagePermissionsPolicy.CanReactOrReply(message))
        {
            return;
        }

        if (_editingMessage is not null)
        {
            CancelEditing(restoreFocus: false);
        }

        DismissMentionAutocomplete();
        _replyingMessage = message;
        string senderName = string.IsNullOrWhiteSpace(message.SenderDisplayName)
            ? message.SenderIdentity
            : message.SenderDisplayName;
        ReplyBannerTitleText.Text = IsChineseUiCulture()
            ? $"正在回复 {senderName}"
            : $"Replying to {senderName}";
        string bodyPreview = (message.Body ?? string.Empty)
            .Replace("\r\n", " ", StringComparison.Ordinal)
            .Replace('\n', ' ')
            .Trim();
        ReplyBannerPreviewText.Text = bodyPreview.Length > 0
            ? bodyPreview
            : (message.AttachmentIds is { Count: > 0 } ? DirectMessageFormatter.ImagePlaceholder : string.Empty);
        UiMotionHelper.AnimateVisibility(
            ReplyBannerBorder,
            visible: true,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom);

        if (ComposerTextBox.IsEnabled)
        {
            ComposerTextBox.Focus(FocusState.Programmatic);
        }
    }

    /// <summary>Exits reply mode and collapses the reply banner while optionally preserving composer focus.</summary>
    public void CancelReplying(bool restoreFocus = true)
    {
        _replyingMessage = null;
        UiMotionHelper.AnimateVisibility(
            ReplyBannerBorder,
            visible: false,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom,
            onExitCompleted: () =>
            {
                if (_replyingMessage is null)
                {
                    ReplyBannerPreviewText.Text = string.Empty;
                }
            });

        if (restoreFocus && ComposerTextBox.IsEnabled)
        {
            ComposerTextBox.Focus(FocusState.Programmatic);
        }
    }

    /// <summary>Enters edit mode for <paramref name="message"/>, pre-fills draft, focuses composer, and highlights target row.</summary>
    public void StartEditing(ChatMessage message)
    {
        if (message is null || message.IsSystem || message.DeletedAt is not null || !ComposerQuickEditResolver.IsServerConfirmed(message))
        {
            return;
        }

        if (_replyingMessage is not null)
        {
            CancelReplying(restoreFocus: false);
        }

        DismissMentionAutocomplete();
        _editingMessage = message;
        _selectedMentionIdentities.Clear();
        if (message.MentionIdentities is { Count: > 0 } existingMentions)
        {
            foreach (string id in existingMentions)
            {
                if (!string.IsNullOrWhiteSpace(id))
                {
                    _selectedMentionIdentities.Add(id.Trim());
                }
            }
        }

        _selectedMentionAll = !IsDirectConversation && message.MentionAll;
        EditBannerTitleText.Text = LocalizeUi("Editing message", "正在编辑消息");
        EditBannerPreviewText.Text = (message.Body ?? string.Empty)
            .Replace("\r\n", " ", StringComparison.Ordinal)
            .Replace('\n', ' ')
            .Trim();
        UiMotionHelper.AnimateVisibility(
            EditBannerBorder,
            visible: true,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom);

        ComposerTextBox.Text = message.Body ?? string.Empty;
        ComposerTextBox.SelectionStart = ComposerTextBox.Text.Length;
        ComposerTextBox.SelectionLength = 0;
        ComposerTextBox.Focus(FocusState.Programmatic);
        UpdateSendButtonEnabled();
        ScrollAndHighlightMessage(message.Id);
    }

    /// <summary>Exits edit mode, collapses the edit banner, clears the draft, and optionally keeps focus in the composer.</summary>
    public void CancelEditing(bool restoreFocus = true)
    {
        bool wasEditing = _editingMessage is not null || EditBannerBorder.Visibility == Visibility.Visible;
        _editingMessage = null;
        UiMotionHelper.AnimateVisibility(
            EditBannerBorder,
            visible: false,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom,
            onExitCompleted: () =>
            {
                if (_editingMessage is null)
                {
                    EditBannerPreviewText.Text = string.Empty;
                }
            });

        if (wasEditing)
        {
            ComposerTextBox.Text = string.Empty;
            _selectedMentionIdentities.Clear();
            _selectedMentionAll = false;
            DismissMentionAutocomplete();
            UpdateSendButtonEnabled();
        }

        if (restoreFocus && ComposerTextBox.IsEnabled)
        {
            ComposerTextBox.Focus(FocusState.Programmatic);
        }
    }

    /// <summary>Restores the edit banner and draft text after a failed edit <c>PATCH</c> request.</summary>
    public void RestoreFailedEdit(ChatMessage previousTarget, string draftText, bool onlyIfIdle = false)
    {
        if (previousTarget is null)
        {
            return;
        }

        if (onlyIfIdle && (_editingMessage is not null || !string.IsNullOrEmpty(ComposerTextBox.Text)))
        {
            return;
        }

        DismissMentionAutocomplete();
        _editingMessage = previousTarget;
        _selectedMentionIdentities.Clear();
        if (previousTarget.MentionIdentities is { Count: > 0 } existingMentions)
        {
            foreach (string id in existingMentions)
            {
                if (!string.IsNullOrWhiteSpace(id))
                {
                    _selectedMentionIdentities.Add(id.Trim());
                }
            }
        }

        _selectedMentionAll = !IsDirectConversation && previousTarget.MentionAll;
        EditBannerTitleText.Text = LocalizeUi("Editing message", "正在编辑消息");
        EditBannerPreviewText.Text = (previousTarget.Body ?? string.Empty)
            .Replace("\r\n", " ", StringComparison.Ordinal)
            .Replace('\n', ' ')
            .Trim();
        UiMotionHelper.AnimateVisibility(
            EditBannerBorder,
            visible: true,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom);

        ComposerTextBox.Text = draftText ?? string.Empty;
        ComposerTextBox.SelectionStart = ComposerTextBox.Text.Length;
        ComposerTextBox.SelectionLength = 0;
        if (ComposerTextBox.IsEnabled)
        {
            ComposerTextBox.Focus(FocusState.Programmatic);
        }

        UpdateSendButtonEnabled();
    }

    private void ScrollAndHighlightMessage(string messageId)
    {
        if (string.IsNullOrWhiteSpace(messageId))
        {
            return;
        }

        ClearMessageHighlight();
        _highlightedMessageId = messageId;

        if (!_highlightTargetsByMessageId.ContainsKey(messageId) && _foldedCount > 0)
        {
            int idx = _messages.FindIndex(m => string.Equals(m.Id, messageId, StringComparison.Ordinal));
            if (idx >= 0 && idx < _foldedCount)
            {
                _foldedCount = idx;
                SyncMessageListIncremental(animateLastMessage: false);
                UpdateShowEarlierVisual();
            }
        }

        if (_highlightTargetsByMessageId.TryGetValue(messageId, out Border? target))
        {
            UiMotionHelper.AnimateBorderHighlight(
                target,
                _editHighlightBrush.Color,
                highlighted: true,
                _animationsEnabled,
                targetOpacity: 0.72);
            target.StartBringIntoView(new BringIntoViewOptions
            {
                VerticalAlignmentRatio = 0.5,
                AnimationDesired = _animationsEnabled,
            });
        }

        if (_highlightTimer is null && DispatcherQueue is not null)
        {
            _highlightTimer = DispatcherQueue.CreateTimer();
            _highlightTimer.Interval = TimeSpan.FromSeconds(UiMotionTokens.HighlightDurationSeconds);
            _highlightTimer.IsRepeating = false;
            _highlightTimer.Tick += HighlightTimer_Tick;
        }

        if (_highlightTimer is not null)
        {
            _highlightTimer.Stop();
            _highlightTimer.Interval = TimeSpan.FromSeconds(UiMotionTokens.HighlightDurationSeconds);
            _highlightTimer.Start();
        }
    }

    private void HighlightTimer_Tick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args) =>
        ClearMessageHighlight();

    private void ClearMessageHighlight()
    {
        _highlightTimer?.Stop();
        if (!string.IsNullOrEmpty(_highlightedMessageId)
            && _highlightTargetsByMessageId.TryGetValue(_highlightedMessageId, out Border? prev))
        {
            UiMotionHelper.AnimateBorderHighlight(
                prev,
                _editHighlightBrush.Color,
                highlighted: false,
                _animationsEnabled,
                targetOpacity: 0.72);
        }

        _highlightedMessageId = null;
    }

    private static bool IsChineseUiCulture() =>
        CultureInfo.CurrentUICulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase);

    private static string LocalizeUi(string en, string zhHans) =>
        IsChineseUiCulture() ? zhHans : en;

    private void ComposerTextBox_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        // Strict key precedence: IME > @mention autocomplete > Up-Arrow quick edit / Esc cancel edit > normal caret movement.
        // WinUI 3 TextBox lacks IsComposing and VirtualKey lacks a named VK_PROCESSKEY (229) member.
        if (_isImeComposing || (int)e.Key == 229 || (int)e.OriginalKey == 229)
        {
            return;
        }

        if (_mentionPopoverVisible && _mentionCandidates.Count > 0)
        {
            if (e.Key == global::Windows.System.VirtualKey.Down)
            {
                _mentionSelectedIndex = (_mentionSelectedIndex + 1) % _mentionCandidates.Count;
                RenderMentionSuggestions();
                ScrollSelectedMentionIntoView();
                e.Handled = true;
                return;
            }

            if (e.Key == global::Windows.System.VirtualKey.Up)
            {
                _mentionSelectedIndex = (_mentionSelectedIndex - 1 + _mentionCandidates.Count) % _mentionCandidates.Count;
                RenderMentionSuggestions();
                ScrollSelectedMentionIntoView();
                e.Handled = true;
                return;
            }

            if (e.Key == global::Windows.System.VirtualKey.Escape)
            {
                DismissMentionAutocomplete();
                e.Handled = true;
                return;
            }

            if (e.Key == global::Windows.System.VirtualKey.Tab)
            {
                AcceptMentionCandidate(_mentionCandidates[_mentionSelectedIndex]);
                e.Handled = true;
                return;
            }

            if (e.Key == global::Windows.System.VirtualKey.Enter)
            {
                global::Windows.UI.Core.CoreVirtualKeyStates shiftDown =
                    InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Shift);
                if ((shiftDown & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != global::Windows.UI.Core.CoreVirtualKeyStates.Down)
                {
                    AcceptMentionCandidate(_mentionCandidates[_mentionSelectedIndex]);
                    e.Handled = true;
                    return;
                }
            }
        }

        if (e.Key == global::Windows.System.VirtualKey.Escape)
        {
            if (ComposerQuickEditResolver.ResolveEscapeAction(
                isImeComposing: false,
                isMentionPopoverOpen: false,
                isEditingMessage: _editingMessage is not null) == ComposerQuickEditKeyAction.CancelEdit)
            {
                CancelEditing(restoreFocus: true);
                e.Handled = true;
                return;
            }

            if (_replyingMessage is not null)
            {
                CancelReplying(restoreFocus: true);
                e.Handled = true;
                return;
            }
        }

        if (e.Key == global::Windows.System.VirtualKey.Up)
        {
            global::Windows.UI.Core.CoreVirtualKeyStates ctrlDown =
                InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Control);
            global::Windows.UI.Core.CoreVirtualKeyStates altDown =
                InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Menu);
            global::Windows.UI.Core.CoreVirtualKeyStates shiftDown =
                InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Shift);
            bool hasModifier =
                (ctrlDown & global::Windows.UI.Core.CoreVirtualKeyStates.Down) == global::Windows.UI.Core.CoreVirtualKeyStates.Down
                || (altDown & global::Windows.UI.Core.CoreVirtualKeyStates.Down) == global::Windows.UI.Core.CoreVirtualKeyStates.Down
                || (shiftDown & global::Windows.UI.Core.CoreVirtualKeyStates.Down) == global::Windows.UI.Core.CoreVirtualKeyStates.Down;

            if (!hasModifier)
            {
                ChatMessage? quickEditTarget = ComposerQuickEditResolver.FindLatestEditableMessage(_messages, _localIdentity);
                ComposerQuickEditKeyAction action = ComposerQuickEditResolver.ResolveArrowUpAction(
                    isImeComposing: false,
                    isMentionPopoverOpen: false,
                    isComposerEmpty: string.IsNullOrEmpty(ComposerTextBox.Text),
                    hasPendingAttachments: _pendingAttachments.Count > 0,
                    isReplying: _replyingMessage is not null,
                    isAlreadyEditing: _editingMessage is not null,
                    hasEditableMessage: quickEditTarget is not null);
                if (action == ComposerQuickEditKeyAction.EditLastMessage && quickEditTarget is not null)
                {
                    StartEditing(quickEditTarget);
                    e.Handled = true;
                    return;
                }
            }
        }

        if (e.Key == global::Windows.System.VirtualKey.V)
        {
            global::Windows.UI.Core.CoreVirtualKeyStates ctrlState =
                InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Control);
            global::Windows.UI.Core.CoreVirtualKeyStates altState =
                InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Menu);
            bool isCtrlDown =
                (ctrlState & global::Windows.UI.Core.CoreVirtualKeyStates.Down) ==
                global::Windows.UI.Core.CoreVirtualKeyStates.Down;
            bool isAltDown =
                (altState & global::Windows.UI.Core.CoreVirtualKeyStates.Down) ==
                global::Windows.UI.Core.CoreVirtualKeyStates.Down;

            // Skip AltGr+V on international keyboards.
            if (isCtrlDown && !isAltDown)
            {
                try
                {
                    global::Windows.ApplicationModel.DataTransfer.DataPackageView content =
                        global::Windows.ApplicationModel.DataTransfer.Clipboard.GetContent();
                    bool hasBitmap = content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.Bitmap);
                    bool hasStorageItems = content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems);
                    bool hasText = content.Contains(global::Windows.ApplicationModel.DataTransfer.StandardDataFormats.Text);

                    // Fix #509: ALWAYS inspect StorageItems even when Text is also present on the clipboard
                    // (File Explorer / browser image copies include both formats).
                    if (hasBitmap || hasStorageItems)
                    {
                        e.Handled = true;
                        _ = HandleClipboardPasteAsync(content, hasBitmap, hasStorageItems, hasText);
                        return;
                    }
                }
                catch (Exception ex)
                {
                    RaiseAttachmentFeedback(
                        "Could not paste from clipboard",
                        MumboSessionStore.FormatAttachmentUploadFailureMessage(ex, "Clipboard access failed."),
                        isWarning: false);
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

    private void ComposerOverlayBorder_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (MentionAutocompleteBorder is null || !double.IsFinite(e.NewSize.Height) || e.NewSize.Height <= 0)
        {
            return;
        }

        double bottomOffset = e.NewSize.Height + MentionUiTokens.PopoverBottomSpacing;
        MentionAutocompleteBorder.Margin = new Thickness(14, 0, 14, bottomOffset);

        // The composer grows with attachments and multi-line text: keep the jump button above the
        // capsule and the last message clear of it.
        double fadeHeight = ComposerOverlayBorder.Padding.Top;
        JumpToLatestHost.Margin = new Thickness(
            0, 0, 0, e.NewSize.Height - fadeHeight + TimelineScrollPolicy.JumpButtonBottomSpacing);
        Thickness timelinePadding = TimelineStack.Padding;
        timelinePadding.Bottom = e.NewSize.Height + TimelineScrollPolicy.JumpButtonBottomSpacing;
        TimelineStack.Padding = timelinePadding;
        if (_isAtBottom && _messages.Count > 0)
        {
            ScrollToBottom(disableAnimation: true);
        }
        else
        {
            UpdateJumpToLatestVisual();
        }
    }

    private void ScrollSelectedMentionIntoView()
    {
        if (MentionSuggestionsScrollViewer is null || _mentionSelectedIndex < 0 || _mentionSelectedIndex >= MentionSuggestionsPanel.Children.Count)
        {
            return;
        }

        double targetOffset = _mentionSelectedIndex * (MentionUiTokens.PopoverRowHeight + 2.0);
        double viewport = MentionSuggestionsScrollViewer.ViewportHeight;
        if (viewport <= 0)
        {
            return;
        }

        double current = MentionSuggestionsScrollViewer.VerticalOffset;
        if (targetOffset < current)
        {
            MentionSuggestionsScrollViewer.ChangeView(null, targetOffset, null, disableAnimation: true);
        }
        else if (targetOffset + MentionUiTokens.PopoverRowHeight > current + viewport)
        {
            MentionSuggestionsScrollViewer.ChangeView(
                null,
                Math.Max(0, targetOffset + MentionUiTokens.PopoverRowHeight - viewport),
                null,
                disableAnimation: true);
        }
    }

    private void SendButton_Click(object sender, RoutedEventArgs e)
    {
        TrySubmitComposer();
    }

    private void UpdateMentionAutocomplete()
    {
        if (!_isConnected || !ComposerTextBox.IsEnabled)
        {
            DismissMentionAutocomplete();
            return;
        }

        string text = ComposerTextBox.Text ?? string.Empty;
        int caret = ComposerTextBox.SelectionStart;
        MentionActiveQuery? active = MentionQueryParser.ExtractActiveQuery(text, caret);
        if (active is null)
        {
            DismissMentionAutocomplete();
            return;
        }

        IReadOnlyList<MentionCandidate> pool = MentionCandidatesProvider?.Invoke() ?? [];
        IReadOnlyList<MentionCandidate> ranked = MentionCandidateSorter.Filter(
            active.Value.Query,
            pool,
            _localIdentity,
            includeAll: !IsDirectConversation,
            isDirectMessage: IsDirectConversation,
            maxResults: MentionUiTokens.PopoverMaxVisibleRows * 3);

        if (ranked.Count == 0)
        {
            DismissMentionAutocomplete();
            return;
        }

        _activeMentionQuery = active;
        _mentionCandidates = ranked;
        _mentionSelectedIndex = Math.Clamp(_mentionSelectedIndex, 0, ranked.Count - 1);
        _mentionPopoverVisible = true;
        double chromeOpacity = _isWindowActive ? 1.0 : LiquidGlassMaterialPolicy.InactiveChromeOpacity;
        UiMotionHelper.AnimateVisibility(
            MentionAutocompleteBorder,
            visible: true,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Bottom,
            targetVisibleOpacity: chromeOpacity);
        RenderMentionSuggestions();
    }

    private void DismissMentionAutocomplete()
    {
        _activeMentionQuery = null;
        _mentionCandidates = [];
        _mentionSelectedIndex = 0;
        _mentionPopoverVisible = false;
        if (MentionAutocompleteBorder is not null)
        {
            UiMotionHelper.AnimateVisibility(
                MentionAutocompleteBorder,
                visible: false,
                UiMotionTokenKind.BannerSlide,
                _animationsEnabled,
                edge: BannerSlideEdge.Bottom,
                onExitCompleted: () =>
                {
                    if (!_mentionPopoverVisible)
                    {
                        MentionSuggestionsPanel?.Children.Clear();
                    }
                });
        }
        else
        {
            MentionSuggestionsPanel?.Children.Clear();
        }
    }

    private void RenderMentionSuggestions()
    {
        MentionSuggestionsPanel.Children.Clear();
        for (int i = 0; i < _mentionCandidates.Count; i++)
        {
            MentionCandidate candidate = _mentionCandidates[i];
            bool isSelected = i == _mentionSelectedIndex;
            var rowGrid = new Grid { ColumnSpacing = 10 };
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            Border avatar;
            if (candidate.IsAll)
            {
                avatar = new Border
                {
                    Width = MentionUiTokens.PopoverAvatarSize,
                    Height = MentionUiTokens.PopoverAvatarSize,
                    CornerRadius = new CornerRadius(MentionUiTokens.PopoverAvatarSize / 2.0),
                    Background = _mentionBadgeBg,
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = new TextBlock
                    {
                        Text = "@",
                        FontSize = 12,
                        FontWeight = FontWeights.Bold,
                        Foreground = _mentionAllBadgeFgBrush,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                    },
                };
            }
            else
            {
                (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(candidate.Identity);
                avatar = new Border
                {
                    Width = MentionUiTokens.PopoverAvatarSize,
                    Height = MentionUiTokens.PopoverAvatarSize,
                    CornerRadius = new CornerRadius(MentionUiTokens.PopoverAvatarSize / 2.0),
                    Background = BrushFromArgb(0xFF, r, g, b),
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = new TextBlock
                    {
                        Text = AvatarFallbackStyle.GetInitialCharacter(candidate.DisplayName, candidate.Identity),
                        FontSize = 11,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = _whiteBrush,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                    },
                };
            }

            Grid.SetColumn(avatar, 0);
            rowGrid.Children.Add(avatar);

            var labelStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 0 };
            if (candidate.IsAll)
            {
                labelStack.Children.Add(new TextBlock
                {
                    Text = "@all",
                    FontSize = 13,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = _primaryTextBrush,
                });
                labelStack.Children.Add(new TextBlock
                {
                    Text = "Notify everyone in channel",
                    FontSize = 11,
                    Foreground = _mutedTextBrush,
                });
            }
            else
            {
                string? candidateHandle = ResolvedIdentitySummary.ResolvePreferredHandle(username: null, candidate.Identity);
                var nameRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                nameRow.Children.Add(new TextBlock
                {
                    Text = candidate.DisplayName,
                    FontSize = 13,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = _primaryTextBrush,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                });
                if (candidateHandle is not null)
                {
                    nameRow.Children.Add(new TextBlock
                    {
                        Text = $"@{candidateHandle}",
                        FontSize = 11,
                        Foreground = _mutedTextBrush,
                        VerticalAlignment = VerticalAlignment.Center,
                    });
                }
                labelStack.Children.Add(nameRow);
            }

            Grid.SetColumn(labelStack, 1);
            rowGrid.Children.Add(labelStack);

            if (candidate.IsAll)
            {
                var trailing = new TextBlock
                {
                    Text = "@all",
                    FontSize = 11,
                    FontFamily = _monoFontFamily,
                    Foreground = _mutedTextBrush,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                Grid.SetColumn(trailing, 2);
                rowGrid.Children.Add(trailing);
            }
            else if (candidate.IsInActiveChannel)
            {
                var dot = new Microsoft.UI.Xaml.Shapes.Ellipse
                {
                    Width = 6,
                    Height = 6,
                    Fill = _mentionOnlineDotBrush,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                Grid.SetColumn(dot, 2);
                rowGrid.Children.Add(dot);
            }

            var row = new Border
            {
                MinHeight = MentionUiTokens.PopoverRowHeight,
                Padding = new Thickness(MentionUiTokens.PopoverRowHorizontalPadding, 4, MentionUiTokens.PopoverRowHorizontalPadding, 4),
                CornerRadius = new CornerRadius(MentionUiTokens.PopoverRowCornerRadius),
                Background = isSelected ? _mentionRowSelectedBgBrush : _transparentBrush,
                Child = rowGrid,
            };
            if (isSelected)
            {
                UiMotionHelper.PlayCrossfade(
                    row,
                    _animationsEnabled,
                    UiMotionTokenKind.SelectionHighlight,
                    fromOpacity: 0.72,
                    toOpacity: 1.0);
            }

            string? a11yHandle = candidate.IsAll
                ? null
                : ResolvedIdentitySummary.ResolvePreferredHandle(username: null, candidate.Identity);
            string a11y = candidate.IsAll
                ? "Mention everyone (@all)"
                : a11yHandle is not null
                    ? (candidate.IsInActiveChannel ? $"{candidate.DisplayName}, @{a11yHandle}, In channel" : $"{candidate.DisplayName}, @{a11yHandle}")
                    : (candidate.IsInActiveChannel ? $"{candidate.DisplayName}, In channel" : candidate.DisplayName);
            AutomationProperties.SetName(row, a11y);

            int capturedIndex = i;
            row.PointerEntered += (_, _) =>
            {
                if (_mentionSelectedIndex != capturedIndex)
                {
                    _mentionSelectedIndex = capturedIndex;
                    RenderMentionSuggestions();
                }
            };
            row.Tapped += (_, args) =>
            {
                args.Handled = true;
                AcceptMentionCandidate(candidate);
            };
            MentionSuggestionsPanel.Children.Add(row);
        }
    }

    private void AcceptMentionCandidate(MentionCandidate candidate)
    {
        if (_activeMentionQuery is not MentionActiveQuery query)
        {
            DismissMentionAutocomplete();
            return;
        }

        string text = ComposerTextBox.Text ?? string.Empty;
        int start = Math.Clamp(query.StartUtf16Index, 0, text.Length);
        int end = Math.Clamp(query.EndUtf16Index, start, text.Length);
        string insertion = candidate.IsAll ? "@all " : $"@{candidate.Identity} ";
        string updated = string.Concat(text[..start], insertion, text[end..]);

        if (candidate.IsAll)
        {
            if (!IsDirectConversation)
            {
                _selectedMentionAll = true;
            }
        }
        else if (!string.IsNullOrWhiteSpace(candidate.Identity))
        {
            _selectedMentionIdentities.Add(candidate.Identity.Trim());
        }

        DismissMentionAutocomplete();
        ComposerTextBox.Text = updated;
        ComposerTextBox.SelectionStart = Math.Min(start + insertion.Length, updated.Length);
        ComposerTextBox.SelectionLength = 0;
        ComposerTextBox.Focus(FocusState.Programmatic);
        UpdateSendButtonEnabled();
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
