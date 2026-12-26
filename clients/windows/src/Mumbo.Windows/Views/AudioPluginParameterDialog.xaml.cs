using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>
/// Modal dialog for editing a single DSP plugin slot's bypass state, stage gain, wet/dry mix,
/// and built-in parameters with monospaced numeric readouts and Reset Defaults support.
/// </summary>
public sealed partial class AudioPluginParameterDialog : ContentDialog
{
    private readonly FontFamily _monospaceFont = new("Cascadia Mono, Consolas");
    private AudioPluginSlot _workingSlot;
    private bool _isUpdating = true;

    public AudioPluginParameterDialog(AudioPluginSlot slot)
    {
        ArgumentNullException.ThrowIfNull(slot);
        _workingSlot = slot.Normalized();

        InitializeComponent();

        Title = $"{_workingSlot.Name} Parameters";
        PluginGlyphIcon.Glyph = AudioPluginCatalog.Glyph(_workingSlot.Kind);
        PluginNameText.Text = _workingSlot.Name;
        PluginCategoryText.Text = AudioPluginCatalog.CategoryName(_workingSlot.Kind);

        SyncControlsFromWorkingSlot();
        _isUpdating = false;
    }

    /// <summary>Updated slot returned when the user clicks Apply; <see langword="null"/> if cancelled.</summary>
    public AudioPluginSlot? ResultSlot { get; private set; }

    private void SyncControlsFromWorkingSlot()
    {
        bool prev = _isUpdating;
        _isUpdating = true;
        try
        {
            BypassToggle.IsOn = _workingSlot.Bypassed;

            int gainPercent = (int)Math.Round(Math.Clamp(_workingSlot.StageGain, 0.0, 2.0) * 100.0);
            StageGainSlider.Value = gainPercent;
            StageGainValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{gainPercent}%");

            int mixPercent = (int)Math.Round(Math.Clamp(_workingSlot.Mix, 0.0, 1.0) * 100.0);
            MixSlider.Value = mixPercent;
            MixValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{mixPercent}%");

            RebuildParameterSliders();
        }
        finally
        {
            _isUpdating = prev;
        }
    }

    private void RebuildParameterSliders()
    {
        ParametersPanel.Children.Clear();
        if (_workingSlot.Parameters.Count == 0)
        {
            ParametersPanel.Children.Add(new TextBlock
            {
                Text = "This processor exposes no editable parameters.",
                FontSize = 12,
                Opacity = 0.7,
            });
            return;
        }

        foreach (AudioPluginParameter param in _workingSlot.Parameters)
        {
            AudioPluginParameter safe = param.Normalized();
            var rowStack = new StackPanel { Spacing = 4 };

            var headerGrid = new Grid();
            headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var nameText = new TextBlock
            {
                Text = safe.Name,
                FontSize = 12,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var valueText = new TextBlock
            {
                Text = safe.FormatValue(),
                FontSize = 12,
                FontFamily = _monospaceFont,
                Opacity = 0.85,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center,
            };

            Grid.SetColumn(nameText, 0);
            Grid.SetColumn(valueText, 1);
            headerGrid.Children.Add(nameText);
            headerGrid.Children.Add(valueText);

            var slider = new Slider
            {
                Minimum = safe.MinValue,
                Maximum = safe.MaxValue,
                StepFrequency = safe.Step,
                Value = safe.ClampValue(safe.Value),
                IsThumbToolTipEnabled = false,
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(slider, safe.Name);

            string paramId = safe.Id;
            slider.ValueChanged += (_, args) =>
            {
                if (_isUpdating)
                {
                    return;
                }

                double clamped = safe.ClampValue(args.NewValue);
                _workingSlot = _workingSlot.WithParameterValue(paramId, clamped);
                valueText.Text = (safe with { Value = clamped }).FormatValue();
            };

            rowStack.Children.Add(headerGrid);
            rowStack.Children.Add(slider);
            ParametersPanel.Children.Add(rowStack);
        }
    }

    private void BypassToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        _workingSlot = _workingSlot.WithBypassed(BypassToggle.IsOn);
    }

    private void StageGainSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        double linear = AudioPluginSlot.ClampStageGain(e.NewValue / 100.0);
        _workingSlot = _workingSlot.WithStageGain(linear);
        int gainPercent = (int)Math.Round(linear * 100.0);
        StageGainValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{gainPercent}%");
    }

    private void MixSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        double mix = AudioPluginSlot.ClampMix(e.NewValue / 100.0);
        _workingSlot = _workingSlot.WithMix(mix);
        int mixPercent = (int)Math.Round(mix * 100.0);
        MixValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{mixPercent}%");
    }

    private void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        ResultSlot = _workingSlot.Normalized();
    }

    private void OnSecondaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        // Keep the dialog open so users can inspect reset defaults before clicking Apply.
        args.Cancel = true;
        _workingSlot = _workingSlot.ResetParametersToDefault();
        SyncControlsFromWorkingSlot();
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        ResultSlot = null;
    }
}
