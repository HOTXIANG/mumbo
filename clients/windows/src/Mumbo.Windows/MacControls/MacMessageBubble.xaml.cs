using System.Numerics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Mumbo.Core.Models;

namespace Mumbo.Windows.MacControls;

/// <summary>One chat message: optional sender pill, bubble with optional tail, optional delivery status.</summary>
public sealed partial class MacMessageBubble : UserControl
{
    private bool _isOutgoing;
    private bool _showsTail;
    private string _text = "";
    private string? _sender;
    private string? _time;
    private string? _status;

    public MacMessageBubble()
    {
        InitializeComponent();
        HorizontalAlignment = HorizontalAlignment.Left;
    }

    public string Text
    {
        get => _text;
        set
        {
            _text = value;
            IncomingText.Text = OutgoingText.Text = value;
        }
    }

    public bool IsOutgoing
    {
        get => _isOutgoing;
        set
        {
            _isOutgoing = value;
            HorizontalAlignment = value ? HorizontalAlignment.Right : HorizontalAlignment.Left;
            BubbleRoot.HorizontalAlignment = HorizontalAlignment;
            IncomingSurface.Visibility = IncomingText.Visibility = value ? Visibility.Collapsed : Visibility.Visible;
            OutgoingSurface.Visibility = OutgoingText.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    /// <summary>Only the last bubble of a group has a tail.</summary>
    public bool ShowsTail
    {
        get => _showsTail;
        set
        {
            _showsTail = value;
            IncomingSurface.Tail = value ? MacBubbleTail.Left : MacBubbleTail.None;
            OutgoingSurface.Tail = value ? MacBubbleTail.Right : MacBubbleTail.None;
        }
    }

    /// <summary>Sender name for the pill above the first bubble of a group; null hides the pill.</summary>
    public string? Sender
    {
        get => _sender;
        set
        {
            _sender = value;
            SenderText.Text = value ?? "";
            InitialText.Text = string.IsNullOrEmpty(value)
                ? ""
                : System.Globalization.StringInfo.GetNextTextElement(value).ToUpperInvariant();
            Header.Visibility = string.IsNullOrEmpty(value) ? Visibility.Collapsed : Visibility.Visible;
        }
    }

    public string? Time
    {
        get => _time;
        set
        {
            _time = value;
            TimeTextBlock.Text = value ?? "";
        }
    }

    public string? Status
    {
        get => _status;
        set
        {
            _status = value;
            StatusTextBlock.Text = value ?? "";
            StatusTextBlock.Visibility = string.IsNullOrEmpty(value) ? Visibility.Collapsed : Visibility.Visible;
        }
    }

    /// <summary>Plays the send or receive animation once the bubble has been laid out.</summary>
    public void PlayEntrance()
    {
        void OnLoaded(object sender, RoutedEventArgs e)
        {
            Loaded -= OnLoaded;
            if (IsOutgoing)
            {
                MacMotion.Enter(this, MacMotion.OutgoingFlyIn, new Vector2(14, 18), 0.92f, Vector2.One);
            }
            else
            {
                MacMotion.Enter(this, MacMotion.IncomingPopIn, new Vector2(-10, 8), 0.94f, Vector2.UnitY);
            }
        }

        Loaded += OnLoaded;
    }
}
