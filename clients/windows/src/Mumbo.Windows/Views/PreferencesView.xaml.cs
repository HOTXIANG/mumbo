using System.Diagnostics;
using System.Globalization;
using System.Reflection;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows.Views;

/// <summary>Tabs available in the NeoMumble-aligned Preferences view.</summary>
public enum PreferencesTab
{
    General = 0,
    Profile = 1,
    Input = 2,
    Output = 3,
    Notifications = 4,
    Logging = 5,
    About = 6,
}

/// <summary>Transmit mode options presented in Preferences Input settings.</summary>
public enum PreferencesTransmitMode
{
    VoiceActivity = 0,
    PushToTalk = 1,
    Continuous = 2,
}

/// <summary>Voice Activity Detection mode options.</summary>
public enum PreferencesVadDetectionMode
{
    Amplitude = 0,
    SignalToNoise = 1,
}

/// <summary>Runtime log verbosity levels.</summary>
public enum PreferencesLogLevel
{
    Trace = 0,
    Debug = 1,
    Info = 2,
    Warn = 3,
    Error = 4,
}

/// <summary>Event arguments raised when VAD thresholds, hold time, or detection mode change.</summary>
public sealed class VadThresholdsChangedEventArgs : EventArgs
{
    public VadThresholdsChangedEventArgs(
        float lowerThreshold,
        float upperThreshold,
        int holdMilliseconds,
        PreferencesVadDetectionMode detectionMode)
    {
        LowerThreshold = lowerThreshold;
        UpperThreshold = upperThreshold;
        HoldMilliseconds = holdMilliseconds;
        DetectionMode = detectionMode;
    }

    public float LowerThreshold { get; }

    public float UpperThreshold { get; }

    public int HoldMilliseconds { get; }

    public PreferencesVadDetectionMode DetectionMode { get; }
}

/// <summary>Snapshot of General preferences selections.</summary>
public sealed record GeneralPreferencesSnapshot(
    string LanguageCode,
    string Appearance,
    bool ShowHiddenChannels,
    bool MinimizeToTray,
    bool ConfirmBeforeDisconnect);

/// <summary>Snapshot of fine-grained Notification preference toggles.</summary>
public sealed record NotificationPreferencesSnapshot(
    bool UserJoined,
    bool UserLeft,
    bool ChatMention,
    bool MutedAlert,
    bool ConnectionLost,
    bool PushToTalkSoundCue);

/// <summary>
/// WinUI 3 replication of NeoMumble's macOS tabbed Preferences view
/// (General, Input, Output, Notifications, Logging, and About).
/// </summary>
public sealed partial class PreferencesView : UserControl
{
    private const double OutputVolumeSnapWindow = 0.025;
    private const double MinMasterVolume = 0.0;
    private const double MaxMasterVolume = 2.0;

    private static readonly SolidColorBrush TransparentBrush = new(Colors.Transparent);
    private static readonly SolidColorBrush WhiteBrush = new(Colors.White);
    private static readonly SolidColorBrush StatusSuccessBgBrush = BrushFromArgb(0x28, 0x30, 0xD1, 0x58);
    private static readonly SolidColorBrush StatusSuccessBorderBrush = BrushFromArgb(0x66, 0x30, 0xD1, 0x58);
    private static readonly SolidColorBrush StatusSuccessIconBrush = BrushFromArgb(0xFF, 0x30, 0xD1, 0x58);
    private static readonly SolidColorBrush StatusErrorBgBrush = BrushFromArgb(0x2E, 0xFF, 0x45, 0x3A);
    private static readonly SolidColorBrush StatusErrorBorderBrush = BrushFromArgb(0x70, 0xFF, 0x45, 0x3A);
    private static readonly SolidColorBrush StatusErrorIconBrush = BrushFromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly SolidColorBrush StatusInfoBgBrush = BrushFromArgb(0x28, 0x0A, 0x84, 0xFF);
    private static readonly SolidColorBrush StatusInfoBorderBrush = BrushFromArgb(0x66, 0x0A, 0x84, 0xFF);
    private static readonly SolidColorBrush StatusInfoIconBrush = BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF);

    private readonly List<DevicePickerItem> _inputItems = [];
    private readonly List<DevicePickerItem> _outputItems = [];
    private readonly List<ProfilePickerItem> _profileItems = [];
    private readonly List<BitratePickerItem> _bitrateItems = [];

    private PreferencesTab _selectedTab = PreferencesTab.General;
    private PreferencesTransmitMode _transmitMode = PreferencesTransmitMode.VoiceActivity;
    private PreferencesVadDetectionMode _vadDetectionMode = PreferencesVadDetectionMode.Amplitude;
    private float _vadLowerThreshold = VadMeterZones.DefaultLowerThreshold;
    private float _vadUpperThreshold = VadMeterZones.DefaultUpperThreshold;
    private AudioQualityProfile _audioQualityProfile = AudioQualityProfile.Voice;
    private uint _audioBitrateBps = AudioQualityDefaults.DefaultBitrateBps;
    private bool _hiResAudioEnabled;
    private bool _autoGainControlEnabled = true;
    private float _lastBgLowerThreshold = float.NaN;
    private float _lastBgUpperThreshold = float.NaN;
    private int _vadHoldMilliseconds = 100;
    private float _currentInputLevel;
    private string? _lastInputSelectedId;
    private string? _lastOutputSelectedId;
    private bool _hasPopulatedInputDevices;
    private bool _hasPopulatedOutputDevices;
    private bool _isUpdatingControls = true;
    private bool _isRefreshingDevices;
    private bool _syncingLoopbackGain;
    private CancellationTokenSource? _refreshCts;
    private string _logFolderPath;
    private string? _profileIdentity;
    private string _profileFallbackDisplayName = string.Empty;
    private bool _profileCanEdit;
    private UserProfile? _loadedProfile;
    private bool _profileBioPreviewMode;
    private bool _isSavingProfile;
    private int _profileLoadGeneration;

    public PreferencesView()
    {
        InitializeComponent();

        _logFolderPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "logs");
        LogFolderPathText.Text = _logFolderPath;

        string? informationalVersion = Assembly.GetExecutingAssembly()
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()
            ?.InformationalVersion;
        string defaultVersion = string.IsNullOrWhiteSpace(informationalVersion)
            ? Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "0.1.0"
            : informationalVersion.Split('+')[0];
        SetVersionInfo(defaultVersion);

        PopulateDefaultDevicePickers();
        PopulateAudioProfilePicker(_audioQualityProfile);
        PopulateAudioBitratePicker(_audioBitrateBps);
        UpdateAudioQualityVisuals();
        UpdateTabSelectionVisuals();
        UpdateTransmitModeVisuals();
        UpdateVadDetectionModeVisuals();
        VadLowerSlider.Value = Math.Round(_vadLowerThreshold * 100.0);
        VadUpperSlider.Value = Math.Round(_vadUpperThreshold * 100.0);
        UpdateVadNumericReadouts();
        UpdateVadMeterVisuals();

        ActualThemeChanged += PreferencesView_ActualThemeChanged;
        Unloaded += PreferencesView_Unloaded;
        _isUpdatingControls = false;
    }

    /// <summary>
    /// Optional async callback wired by the host window to enumerate audio devices off the UI thread.
    /// When set, clicking Refresh Devices awaits this delegate, shows a loading ring, updates both
    /// device pickers, and surfaces any error inline.
    /// </summary>
    public Func<CancellationToken, Task<AudioDeviceList?>>? RefreshDevicesAsync { get; set; }

    /// <summary>Provides the host window HWND required for <see cref="AvatarCropDialog"/> file pickers.</summary>
    public Func<nint>? WindowHandleProvider { get; set; }

    /// <summary>Async callback to fetch the signed-in user's profile from the server.</summary>
    public Func<string, CancellationToken, Task<UserProfile?>>? LoadProfileAsync { get; set; }

    /// <summary>Async callback to save display name and bio changes.</summary>
    public Func<string?, string?, CancellationToken, Task<UserProfile>>? SaveProfileAsync { get; set; }

    /// <summary>Async callback to upload cropped avatar bytes.</summary>
    public Func<byte[], string, CancellationToken, Task<AvatarUploadResponse>>? UploadAvatarAsync { get; set; }

    /// <summary>Async callback to remove the signed-in user's avatar.</summary>
    public Func<CancellationToken, Task>? RemoveAvatarAsync { get; set; }

    /// <summary>Async callback to load avatar bytes for the live preview.</summary>
    public Func<string, string?, CancellationToken, Task<byte[]?>>? LoadAvatarAsync { get; set; }

    /// <summary>Raised when the user switches the active Preferences tab.</summary>
    public event EventHandler<PreferencesTab>? SelectedTabChanged;

    /// <summary>Raised when the user clicks Refresh Devices (in addition to <see cref="RefreshDevicesAsync"/>).</summary>
    public event EventHandler? RefreshDevicesRequested;

    /// <summary>Raised when the user selects a microphone (<c>null</c> means System Default).</summary>
    public event EventHandler<string?>? InputDeviceSelected;

    /// <summary>Raised when the user selects an output device (<c>null</c> means System Default).</summary>
    public event EventHandler<string?>? OutputDeviceSelected;

    /// <summary>Raised when the user switches transmission mode (VAD / PTT / Continuous).</summary>
    public event EventHandler<PreferencesTransmitMode>? TransmitModeChanged;

    /// <summary>Raised when VAD lower/upper thresholds, hold time, or detection mode change.</summary>
    public event EventHandler<VadThresholdsChangedEventArgs>? VadThresholdsChanged;

    /// <summary>Raised when the user clicks "Show VAD Tutorial Again".</summary>
    public event EventHandler? VadTutorialRequested;

    /// <summary>Raised when the user clicks "Change..." on the Push-to-Talk hotkey.</summary>
    public event EventHandler? PttHotkeyChangeRequested;

    /// <summary>Raised when the user clicks "Reset" on the Push-to-Talk hotkey.</summary>
    public event EventHandler? PttHotkeyResetRequested;

    /// <summary>Raised when master output volume changes (0.0 to 2.0, representing 0%–200%).</summary>
    public event EventHandler<double>? MasterOutputVolumeChanged;

    /// <summary>Raised when any notification toggle changes.</summary>
    public event EventHandler<NotificationPreferencesSnapshot>? NotificationPreferencesChanged;

    /// <summary>Raised when the runtime log verbosity changes.</summary>
    public event EventHandler<PreferencesLogLevel>? LogLevelChanged;

    /// <summary>Raised when the user clicks "Open Log Folder".</summary>
    public event EventHandler? OpenLogFolderRequested;

    /// <summary>Raised when any General tab setting changes.</summary>
    public event EventHandler<GeneralPreferencesSnapshot>? GeneralPreferencesChanged;

    /// <summary>Raised when the user selects a loopback test mode (Off / Local / Server).</summary>
    public event EventHandler<LoopbackMode>? LoopbackModeChanged;

    /// <summary>Raised when the user clicks Stop inside the loopback status bar.</summary>
    public event EventHandler? LoopbackStopRequested;

    /// <summary>Raised when the loopback monitor gain slider changes (0.0 to 1.0).</summary>
    public event EventHandler<double>? LoopbackGainChanged;

    /// <summary>Raised when the user selects an audio quality profile preset.</summary>
    public event EventHandler<AudioQualityProfile>? AudioProfileChanged;

    /// <summary>Raised when the user selects a target Opus audio bitrate in bps.</summary>
    public event EventHandler<uint>? AudioBitrateChanged;

    /// <summary>Raised when the user toggles Hi-Res Audio mode.</summary>
    public event EventHandler<bool>? HiResAudioChanged;

    /// <summary>Raised when the user toggles speech-only post-VAD Auto Gain Control.</summary>
    public event EventHandler<bool>? AutoGainControlChanged;

    /// <summary>Raised when the user removes a friend from the inline Social Lists card.</summary>
    public event EventHandler<string>? SocialRemoveFriendRequested;

    /// <summary>Raised when the user unignores a user from the inline Social Lists card.</summary>
    public event EventHandler<string>? SocialUnignoreRequested;

    /// <summary>Raised when the user chooses to edit an entry's local alias &amp; note.</summary>
    public event EventHandler<SocialEntry>? SocialEditAliasNoteRequested;

    /// <summary>Raised when the user removes an alias/note-only social entry.</summary>
    public event EventHandler<string>? SocialRemoveEntryRequested;

    /// <summary>Gets the currently selected tab.</summary>
    public PreferencesTab SelectedTab => _selectedTab;

    /// <summary>Switches the active Preferences tab programmatically.</summary>
    public void SelectTab(PreferencesTab tab)
    {
        if (_selectedTab == tab)
        {
            return;
        }

        _selectedTab = tab;
        UpdateTabSelectionVisuals();
        SelectedTabChanged?.Invoke(this, tab);
    }

    /// <summary>Updates both input and output device pickers from an <see cref="AudioDeviceList"/>.</summary>
    public void UpdateAudioDevices(AudioDeviceList list)
    {
        ArgumentNullException.ThrowIfNull(list);
        UpdateInputDevices(list.Inputs, list.SelectedInputId);
        UpdateOutputDevices(list.Outputs, list.SelectedOutputId);
    }

    /// <summary>Populates the Microphone picker with "System Default" followed by the provided devices.</summary>
    public void UpdateInputDevices(IReadOnlyList<AudioDeviceInfo> devices, string? selectedDeviceId)
    {
        ArgumentNullException.ThrowIfNull(devices);

        string normalizedSelection = AudioDeviceInfo.PickerSelection(selectedDeviceId, devices);
        if (_hasPopulatedInputDevices
            && string.Equals(_lastInputSelectedId, normalizedSelection, StringComparison.Ordinal)
            && DeviceItemsMatch(_inputItems, devices))
        {
            return;
        }

        _isUpdatingControls = true;
        try
        {
            _inputItems.Clear();
            string defaultLabel = AudioDeviceInfo.SystemDefaultDisplayLabel(devices);
            _inputItems.Add(new DevicePickerItem(AudioDeviceInfo.SystemDefaultId, defaultLabel));

            foreach (AudioDeviceInfo device in devices)
            {
                string label = device.IsDefault
                    ? $"{device.Name} (Default)"
                    : device.Name;
                _inputItems.Add(new DevicePickerItem(device.Id, label));
            }

            InputDeviceComboBox.ItemsSource = null;
            InputDeviceComboBox.ItemsSource = _inputItems;
            InputDeviceComboBox.SelectedIndex = FindSelectedIndex(_inputItems, normalizedSelection);
            InputDeviceCountText.Text = FormatDeviceCount(devices.Count, "microphone", "microphones");
            _lastInputSelectedId = normalizedSelection;
            _hasPopulatedInputDevices = true;
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    /// <summary>Populates the Speaker/Headset picker with "System Default" followed by the provided devices.</summary>
    public void UpdateOutputDevices(IReadOnlyList<AudioDeviceInfo> devices, string? selectedDeviceId)
    {
        ArgumentNullException.ThrowIfNull(devices);

        string normalizedSelection = AudioDeviceInfo.PickerSelection(selectedDeviceId, devices);
        if (_hasPopulatedOutputDevices
            && string.Equals(_lastOutputSelectedId, normalizedSelection, StringComparison.Ordinal)
            && DeviceItemsMatch(_outputItems, devices))
        {
            return;
        }

        _isUpdatingControls = true;
        try
        {
            _outputItems.Clear();
            string defaultLabel = AudioDeviceInfo.SystemDefaultDisplayLabel(devices);
            _outputItems.Add(new DevicePickerItem(AudioDeviceInfo.SystemDefaultId, defaultLabel));

            foreach (AudioDeviceInfo device in devices)
            {
                string label = device.IsDefault
                    ? $"{device.Name} (Default)"
                    : device.Name;
                _outputItems.Add(new DevicePickerItem(device.Id, label));
            }

            OutputDeviceComboBox.ItemsSource = null;
            OutputDeviceComboBox.ItemsSource = _outputItems;
            OutputDeviceComboBox.SelectedIndex = FindSelectedIndex(_outputItems, normalizedSelection);
            OutputDeviceCountText.Text = FormatDeviceCount(devices.Count, "output device", "output devices");
            _lastOutputSelectedId = normalizedSelection;
            _hasPopulatedOutputDevices = true;
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    private static bool DeviceItemsMatch(
        IReadOnlyList<DevicePickerItem> currentItems,
        IReadOnlyList<AudioDeviceInfo> incoming)
    {
        if (currentItems.Count != incoming.Count + 1)
        {
            return false;
        }

        string expectedDefault = AudioDeviceInfo.SystemDefaultDisplayLabel(incoming);
        if (!string.Equals(currentItems[0].DisplayName, expectedDefault, StringComparison.Ordinal))
        {
            return false;
        }

        for (int i = 0; i < incoming.Count; i++)
        {
            AudioDeviceInfo device = incoming[i];
            string expectedLabel = device.IsDefault ? $"{device.Name} (Default)" : device.Name;
            DevicePickerItem item = currentItems[i + 1];
            if (!string.Equals(item.DeviceId, device.Id, StringComparison.Ordinal)
                || !string.Equals(item.DisplayName, expectedLabel, StringComparison.Ordinal))
            {
                return false;
            }
        }

        return true;
    }

    /// <summary>Toggles the inline loading indicator on both Input and Output device refresh controls.</summary>
    public void SetDevicesLoading(bool isLoading)
    {
        _isRefreshingDevices = isLoading;
        Visibility ringVisibility = isLoading ? Visibility.Visible : Visibility.Collapsed;

        InputRefreshProgressRing.IsActive = isLoading;
        InputRefreshProgressRing.Visibility = ringVisibility;
        InputRefreshDevicesButton.IsEnabled = !isLoading;

        OutputRefreshProgressRing.IsActive = isLoading;
        OutputRefreshProgressRing.Visibility = ringVisibility;
        OutputRefreshDevicesButton.IsEnabled = !isLoading;
    }

    /// <summary>Displays an inline status or error banner on both Input and Output device sections.</summary>
    public void SetDeviceStatus(string message, bool isError = false, bool isSuccess = false)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            ClearDeviceStatus();
            return;
        }

        SolidColorBrush bg;
        SolidColorBrush border;
        SolidColorBrush iconBrush;
        string glyph;

        if (isError)
        {
            bg = StatusErrorBgBrush;
            border = StatusErrorBorderBrush;
            iconBrush = StatusErrorIconBrush;
            glyph = "\uE783";
        }
        else if (isSuccess)
        {
            bg = StatusSuccessBgBrush;
            border = StatusSuccessBorderBrush;
            iconBrush = StatusSuccessIconBrush;
            glyph = "\uE73E";
        }
        else
        {
            bg = StatusInfoBgBrush;
            border = StatusInfoBorderBrush;
            iconBrush = StatusInfoIconBrush;
            glyph = "\uE946";
        }

        ApplyBanner(InputDeviceStatusBanner, InputDeviceStatusIcon, InputDeviceStatusText, message, bg, border, iconBrush, glyph);
        ApplyBanner(OutputDeviceStatusBanner, OutputDeviceStatusIcon, OutputDeviceStatusText, message, bg, border, iconBrush, glyph);
    }

    /// <summary>Hides the inline audio device status/error banners.</summary>
    public void ClearDeviceStatus()
    {
        InputDeviceStatusBanner.Visibility = Visibility.Collapsed;
        OutputDeviceStatusBanner.Visibility = Visibility.Collapsed;
    }

    /// <summary>Triggers an async refresh via <see cref="RefreshDevicesAsync"/> or raises <see cref="RefreshDevicesRequested"/>.</summary>
    public async Task TriggerRefreshDevicesAsync()
    {
        if (_isRefreshingDevices)
        {
            return;
        }

        RefreshDevicesRequested?.Invoke(this, EventArgs.Empty);

        Func<CancellationToken, Task<AudioDeviceList?>>? callback = RefreshDevicesAsync;
        if (callback is null)
        {
            return;
        }

        _refreshCts?.Cancel();
        _refreshCts?.Dispose();
        _refreshCts = new CancellationTokenSource();
        CancellationToken token = _refreshCts.Token;

        SetDevicesLoading(true);
        SetDeviceStatus("Scanning audio devices...", isError: false, isSuccess: false);

        try
        {
            AudioDeviceList? list = await callback(token);
            if (token.IsCancellationRequested)
            {
                return;
            }

            if (list is null)
            {
                SetDeviceStatus("Audio device enumeration returned no device list.", isError: true);
                return;
            }

            UpdateAudioDevices(list);

            if (list.Inputs.Count == 0 && list.Outputs.Count == 0)
            {
                SetDeviceStatus(
                    "No audio devices were detected. Check Windows sound settings or microphone permissions and try refreshing.",
                    isError: true);
            }
            else
            {
                string summary = string.Format(
                    CultureInfo.InvariantCulture,
                    "Loaded {0} and {1}.",
                    FormatDeviceCount(list.Inputs.Count, "microphone", "microphones"),
                    FormatDeviceCount(list.Outputs.Count, "output device", "output devices"));
                SetDeviceStatus(summary, isError: false, isSuccess: true);
            }
        }
        catch (OperationCanceledException)
        {
            // Cancelled due to unload or subsequent refresh.
        }
        catch (Exception ex)
        {
            SetDeviceStatus($"Failed to refresh audio devices: {ex.Message}", isError: true);
        }
        finally
        {
            SetDevicesLoading(false);
        }
    }

    private bool _isMutedMonitor;

    /// <summary>Updates the live microphone input level shown in the 3-zone VAD meter (0.0 to 1.0).</summary>
    public void SetInputLevel(float level, bool isMutedMonitor = false)
    {
        _currentInputLevel = float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
        _isMutedMonitor = isMutedMonitor;
        UpdateVadMeterVisuals();
    }

    /// <summary>Updates VAD thresholds, hold time, and detection mode without firing change events.</summary>
    public void SetVadThresholds(
        float lower,
        float upper,
        int holdMilliseconds = 100,
        PreferencesVadDetectionMode detectionMode = PreferencesVadDetectionMode.Amplitude)
    {
        (float safeLower, float safeUpper) = VadMeterZones.NormalizeThresholds(lower, upper);
        int safeHold = Math.Clamp(holdMilliseconds, 0, 300);

        _isUpdatingControls = true;
        try
        {
            _vadLowerThreshold = safeLower;
            _vadUpperThreshold = safeUpper;
            _vadHoldMilliseconds = safeHold;
            _vadDetectionMode = detectionMode;

            VadLowerSlider.Value = Math.Round(safeLower * 100.0);
            VadUpperSlider.Value = Math.Round(safeUpper * 100.0);
            VadHoldSlider.Value = safeHold;

            UpdateVadNumericReadouts();
            UpdateVadDetectionModeVisuals();
            UpdateVadMeterVisuals();
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    /// <summary>Sets the active transmission mode without firing <see cref="TransmitModeChanged"/>.</summary>
    public void SetTransmitMode(PreferencesTransmitMode mode)
    {
        _transmitMode = mode;
        UpdateTransmitModeVisuals();
    }

    /// <summary>Maps a <see cref="Mumbo.Core.Models.TransmitMode"/> value into Preferences.</summary>
    public void SetTransmitMode(TransmitMode mode) =>
        SetTransmitMode(mode == TransmitMode.PushToTalk
            ? PreferencesTransmitMode.PushToTalk
            : PreferencesTransmitMode.VoiceActivity);

    /// <summary>Updates the displayed Push-to-Talk hotkey string.</summary>
    public void SetPttHotkeyDisplay(string hotkeyText)
    {
        PttHotkeyText.Text = string.IsNullOrWhiteSpace(hotkeyText) ? "Unassigned" : hotkeyText.Trim();
    }

    /// <summary>Sets the master output volume slider (0.0 to 2.0, representing 0%–200%).</summary>
    public void SetMasterOutputVolume(double volume)
    {
        double normalized = NormalizeMasterVolume(volume);
        int percent = (int)Math.Round(normalized * 100.0);

        _isUpdatingControls = true;
        try
        {
            MasterVolumeSlider.Value = percent;
            MasterVolumeValueText.Text = $"{percent}%";
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    /// <summary>Shows or hides the Output tab Deafen notice banner.</summary>
    public void SetDeafened(bool isDeafened)
    {
        DeafenNoticeBanner.Visibility = isDeafened ? Visibility.Visible : Visibility.Collapsed;
    }

    /// <summary>Shows or hides a non-blocking microphone permission/device warning banner on the Input tab.</summary>
    public void SetMicPermissionWarning(string? message)
    {
        bool hasWarning = !string.IsNullOrWhiteSpace(message);
        MicPermissionWarningBanner.Visibility = hasWarning ? Visibility.Visible : Visibility.Collapsed;
        MicPermissionWarningText.Text = hasWarning ? message : string.Empty;
    }

    /// <summary>Updates the consolidated Audio Loopback Test section inside the Input tab.</summary>
    public void UpdateLoopbackState(
        LoopbackMode mode,
        double gain,
        bool isDeafened,
        float audioLevel,
        float vadLower,
        float vadUpper,
        string? serverDisabledReason,
        LoopbackTelemetry? telemetry)
    {
        bool isActive = mode != LoopbackMode.Off;
        bool isServer = mode == LoopbackMode.Server;

        LoopbackPausedRow.Visibility = isActive ? Visibility.Visible : Visibility.Collapsed;
        LoopbackTelemetryCard.Visibility = isServer ? Visibility.Visible : Visibility.Collapsed;
        LoopbackDeafenWarningText.Visibility = isDeafened ? Visibility.Visible : Visibility.Collapsed;

        LoopbackServerButton.IsEnabled = serverDisabledReason is null;
        LoopbackDisabledReasonText.Visibility = serverDisabledReason is null ? Visibility.Collapsed : Visibility.Visible;
        LoopbackDisabledReasonText.Text = serverDisabledReason ?? string.Empty;

        Brush primaryBrush = ResolveBrush("PrefPrimaryTextBrush", BrushFromArgb(0xFF, 0xF5, 0xF5, 0xF7));
        Brush secondaryBrush = ResolveBrush("PrefSecondaryTextBrush", BrushFromArgb(0xA6, 0x8E, 0x8E, 0x93));
        Brush selectedNeutralBg = ResolveBrush("PrefTabSelectedBgBrush", BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF));

        LoopbackOffButton.Background = mode == LoopbackMode.Off ? selectedNeutralBg : TransparentBrush;
        LoopbackOffButton.Foreground = primaryBrush;
        LoopbackLocalButton.Background = mode == LoopbackMode.Local
            ? BrushFromArgb(0xFF, 0x00, 0x89, 0x7B)
            : TransparentBrush;
        LoopbackLocalButton.Foreground = mode == LoopbackMode.Local ? WhiteBrush : primaryBrush;
        LoopbackServerButton.Background = isServer
            ? BrushFromArgb(0xFF, 0x58, 0x56, 0xD6)
            : TransparentBrush;
        LoopbackServerButton.Foreground = isServer ? WhiteBrush : primaryBrush;

        _syncingLoopbackGain = true;
        try
        {
            double clampedGain = LoopbackDefaults.ClampGain(gain);
            LoopbackGainSlider.Value = clampedGain;
            LoopbackGainValueText.Text = $"{(int)Math.Round(clampedGain * 100)}%";
        }
        finally
        {
            _syncingLoopbackGain = false;
        }

        LoopbackVolumeIcon.Glyph = isDeafened ? "\uE74F" : "\uE767";
        LoopbackVolumeIcon.Foreground = isDeafened
            ? BrushFromArgb(0xFF, 0xFF, 0x45, 0x3A)
            : secondaryBrush;

        float level = isDeafened || !isActive ? 0f : (float.IsFinite(audioLevel) ? Math.Clamp(audioLevel, 0f, 1f) : 0f);
        AudioMeterZone zone = isDeafened || !isActive
            ? AudioMeterZone.Muted
            : level >= vadUpper
                ? AudioMeterZone.Speaking
                : level >= vadLower
                    ? AudioMeterZone.Hold
                    : AudioMeterZone.BelowLower;
        int pct = (int)Math.Round(level * 100);
        LoopbackAudioBar.ApplySnapshot(new AudioMeterSnapshot(
            Level: level,
            PeakLevel: level,
            LowerThreshold: vadLower,
            UpperThreshold: vadUpper,
            ActiveZone: zone,
            IsSuppressed: isDeafened || !isActive,
            IsAboveOpenThreshold: level >= vadUpper,
            IsAboveCloseThreshold: level >= vadLower,
            Percentage: pct));
        LoopbackLevelPercentText.Text = $"{AudioMeterModel.FormatDbfs(level, showInfinityAtFloor: true)} ({pct}%)";

        if (isServer && telemetry is not null)
        {
            LoopbackRttText.Text = telemetry.RttMs is uint rttMs ? $"{rttMs} ms" : "—";
            LoopbackJitterText.Text = telemetry.JitterMs is float jit ? $"{jit:F1} ms" : "—";
            LoopbackLossText.Text = telemetry.PacketLossPct is float loss ? $"{loss:F1}%" : "—";
            LoopbackCodecText.Text = string.IsNullOrWhiteSpace(telemetry.AudioCodec) ? "opus" : telemetry.AudioCodec;
        }
    }

    /// <summary>Updates the selected log verbosity level without firing <see cref="LogLevelChanged"/>.</summary>
    public void SetLogLevel(PreferencesLogLevel level)
    {
        _isUpdatingControls = true;
        try
        {
            LogLevelComboBox.SelectedIndex = (int)level;
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    /// <summary>Updates the displayed log folder path.</summary>
    public void SetLogDirectoryPath(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return;
        }

        _logFolderPath = path;
        LogFolderPathText.Text = path;
    }

    /// <summary>Applies a notification preferences snapshot without firing <see cref="NotificationPreferencesChanged"/>.</summary>
    public void SetNotificationPreferences(NotificationPreferencesSnapshot snapshot)
    {
        ArgumentNullException.ThrowIfNull(snapshot);

        _isUpdatingControls = true;
        try
        {
            NotifyUserJoinToggle.IsOn = snapshot.UserJoined;
            NotifyUserLeaveToggle.IsOn = snapshot.UserLeft;
            NotifyChatMentionToggle.IsOn = snapshot.ChatMention;
            NotifyMutedAlertToggle.IsOn = snapshot.MutedAlert;
            NotifyConnectionLostToggle.IsOn = snapshot.ConnectionLost;
            NotifyPttCueToggle.IsOn = snapshot.PushToTalkSoundCue;
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    /// <summary>Applies a general preferences snapshot without firing <see cref="GeneralPreferencesChanged"/>.</summary>
    public void SetGeneralPreferences(GeneralPreferencesSnapshot snapshot)
    {
        ArgumentNullException.ThrowIfNull(snapshot);

        _isUpdatingControls = true;
        try
        {
            SelectComboItemByTag(LanguageComboBox, snapshot.LanguageCode);
            SelectComboItemByTag(AppearanceComboBox, snapshot.Appearance);
            ShowHiddenChannelsCheckBox.IsChecked = snapshot.ShowHiddenChannels;
            MinimizeToTrayCheckBox.IsChecked = snapshot.MinimizeToTray;
            ConfirmDisconnectCheckBox.IsChecked = snapshot.ConfirmBeforeDisconnect;
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    /// <summary>Updates the compact Social Lists summary counts and inline management rows.</summary>
    public void UpdateSocialLists(SocialListPreferences? socialLists)
    {
        SocialListPreferences effective = socialLists ?? SocialListPreferences.CreateEmpty();
        int friends = effective.FriendCount;
        int ignored = effective.IgnoredCount;
        int aliases = effective.AliasCount;

        SocialFriendsCountText.Text = friends == 1 ? "1 Friend" : $"{friends} Friends";
        SocialIgnoredCountText.Text = $"{ignored} Ignored";
        SocialAliasesCountText.Text = aliases == 1 ? "1 Alias" : $"{aliases} Aliases";

        IReadOnlyList<SocialEntry> entries = effective.GetAllActiveEntries();
        SocialEntriesListPanel.Children.Clear();

        if (entries.Count == 0)
        {
            SocialEmptyStateText.Visibility = Visibility.Visible;
            SocialEntriesListPanel.Visibility = Visibility.Collapsed;
            return;
        }

        SocialEmptyStateText.Visibility = Visibility.Collapsed;
        SocialEntriesListPanel.Visibility = Visibility.Visible;

        Brush subCardBg = ResolveBrush("PrefSubCardBrush", BrushFromArgb(0x66, 0x26, 0x26, 0x2B));
        Brush cardBorder = ResolveBrush("PrefCardBorderBrush", BrushFromArgb(0x1F, 0xFF, 0xFF, 0xFF));
        Brush primaryText = ResolveBrush("PrefPrimaryTextBrush", BrushFromArgb(0xFF, 0xF5, 0xF5, 0xF7));
        Brush secondaryText = ResolveBrush("PrefSecondaryTextBrush", BrushFromArgb(0xA6, 0x8E, 0x8E, 0x93));
        Brush friendBrush = BrushFromArgb(0xFF, 0xFF, 0x37, 0x5F);
        Brush friendBg = BrushFromArgb(0x24, 0xFF, 0x37, 0x5F);
        Brush ignoredBrush = BrushFromArgb(0xFF, 0xFF, 0x9F, 0x0A);
        Brush ignoredBg = BrushFromArgb(0x24, 0xFF, 0x9F, 0x0A);
        Brush aliasBrush = ResolveBrush("PrefAccentIndigoBrush", BrushFromArgb(0xFF, 0x5E, 0x5C, 0xE6));
        Brush aliasBg = BrushFromArgb(0x24, 0x5E, 0x5C, 0xE6);

        foreach (SocialEntry entry in entries)
        {
            var rowGrid = new Grid { ColumnSpacing = 10 };
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var infoStack = new StackPanel { Spacing = 3, VerticalAlignment = VerticalAlignment.Center };
            var titleRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };

            titleRow.Children.Add(new TextBlock
            {
                Text = entry.ResolveLabel(),
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = primaryText,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            });

            if (entry.IsFriend && !entry.IsIgnored)
            {
                titleRow.Children.Add(BuildSocialTag("Friend", friendBrush, friendBg));
            }
            if (entry.IsIgnored)
            {
                titleRow.Children.Add(BuildSocialTag("Ignored", ignoredBrush, ignoredBg));
            }
            if (SocialEntry.NormalizeAlias(entry.Alias) is not null)
            {
                titleRow.Children.Add(BuildSocialTag("Alias", aliasBrush, aliasBg));
            }
            if (SocialEntry.NormalizeNote(entry.Note) is not null)
            {
                titleRow.Children.Add(BuildSocialTag("Note", secondaryText, subCardBg));
            }

            infoStack.Children.Add(titleRow);

            string? note = SocialEntry.NormalizeNote(entry.Note);
            string detail = note is not null
                ? $"{entry.UserId} — {note}"
                : entry.UserId;
            infoStack.Children.Add(new TextBlock
            {
                Text = detail,
                FontSize = 11,
                Foreground = secondaryText,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });

            Grid.SetColumn(infoStack, 0);
            rowGrid.Children.Add(infoStack);

            var actionStack = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 6,
                VerticalAlignment = VerticalAlignment.Center,
            };

            SocialEntry captured = entry;
            var editBtn = new Button
            {
                Content = "Edit",
                FontSize = 11,
                Padding = new Thickness(9, 4, 9, 4),
                CornerRadius = new CornerRadius(6),
            };
            editBtn.Click += (_, _) => SocialEditAliasNoteRequested?.Invoke(this, captured);
            actionStack.Children.Add(editBtn);

            if (entry.IsIgnored)
            {
                var unignoreBtn = new Button
                {
                    Content = "Unignore",
                    FontSize = 11,
                    Padding = new Thickness(9, 4, 9, 4),
                    CornerRadius = new CornerRadius(6),
                };
                unignoreBtn.Click += (_, _) => SocialUnignoreRequested?.Invoke(this, captured.UserId);
                actionStack.Children.Add(unignoreBtn);
            }
            else if (entry.IsFriend)
            {
                var removeFriendBtn = new Button
                {
                    Content = "Remove",
                    FontSize = 11,
                    Padding = new Thickness(9, 4, 9, 4),
                    CornerRadius = new CornerRadius(6),
                };
                removeFriendBtn.Click += (_, _) => SocialRemoveFriendRequested?.Invoke(this, captured.UserId);
                actionStack.Children.Add(removeFriendBtn);
            }
            else
            {
                var removeEntryBtn = new Button
                {
                    Content = "Remove",
                    FontSize = 11,
                    Padding = new Thickness(9, 4, 9, 4),
                    CornerRadius = new CornerRadius(6),
                };
                removeEntryBtn.Click += (_, _) => SocialRemoveEntryRequested?.Invoke(this, captured.UserId);
                actionStack.Children.Add(removeEntryBtn);
            }

            Grid.SetColumn(actionStack, 1);
            rowGrid.Children.Add(actionStack);

            SocialEntriesListPanel.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(12, 8, 12, 8),
                Background = subCardBg,
                BorderBrush = cardBorder,
                BorderThickness = new Thickness(1),
                Child = rowGrid,
            });
        }
    }

    private static Border BuildSocialTag(string text, Brush foreground, Brush background) =>
        new()
        {
            CornerRadius = new CornerRadius(4),
            Padding = new Thickness(5, 1, 5, 1),
            Background = background,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = text,
                FontSize = 9,
                FontWeight = FontWeights.SemiBold,
                Foreground = foreground,
            },
        };

    /// <summary>Sets the version badge strings displayed on the About tab.</summary>
    public void SetVersionInfo(string appVersion, string? coreVersion = null)
    {
        AboutVersionText.Text = string.IsNullOrWhiteSpace(appVersion)
            ? "Version 0.1.0"
            : $"Version {appVersion.Trim()}";

        if (string.IsNullOrWhiteSpace(coreVersion))
        {
            AboutCoreVersionText.Text = string.Empty;
            AboutCoreVersionText.Visibility = Visibility.Collapsed;
        }
        else
        {
            AboutCoreVersionText.Text = $"• core v{coreVersion.Trim()}";
            AboutCoreVersionText.Visibility = Visibility.Visible;
        }
    }

    /// <summary>Updates the signed-in user context displayed on the Profile tab.</summary>
    public void SetProfileContext(
        string? identity,
        string? displayName,
        bool canEditOnServer,
        UserProfile? cachedProfile = null)
    {
        bool identityChanged = !string.Equals(_profileIdentity, identity, StringComparison.Ordinal);
        _profileIdentity = string.IsNullOrWhiteSpace(identity) ? null : identity.Trim();
        _profileFallbackDisplayName = displayName?.Trim() ?? string.Empty;
        _profileCanEdit = canEditOnServer && _profileIdentity is not null;
        if (identityChanged)
        {
            _loadedProfile = null;
        }

        if (cachedProfile is not null)
        {
            _loadedProfile = cachedProfile;
        }

        ProfileDisconnectedCard.Visibility = _profileCanEdit ? Visibility.Collapsed : Visibility.Visible;
        ProfileEditorContent.Visibility = _profileCanEdit ? Visibility.Visible : Visibility.Collapsed;

        if (!_profileCanEdit)
        {
            return;
        }

        ProfileIdentityLabel.Text = $"@{_profileIdentity}";
        SyncProfileDraftsFromLoaded();
        UpdateProfileAvatarVisuals();
        UpdateProfileBioTabVisuals();
        UpdateProfileCountersAndValidation();

        if (_selectedTab == PreferencesTab.Profile && (_loadedProfile is null || identityChanged))
        {
            _ = RefreshProfileFromServerAsync();
        }
    }

    private async Task RefreshProfileFromServerAsync()
    {
        if (!_profileCanEdit || _profileIdentity is null || LoadProfileAsync is null)
        {
            return;
        }

        int gen = ++_profileLoadGeneration;
        string identity = _profileIdentity;
        SetProfileBusy(true);
        ProfileStatusBanner.Visibility = Visibility.Collapsed;
        try
        {
            UserProfile? profile = await LoadProfileAsync(identity, CancellationToken.None);
            if (gen != _profileLoadGeneration)
            {
                return;
            }

            if (profile is not null)
            {
                _loadedProfile = profile;
                SyncProfileDraftsFromLoaded();
                UpdateProfileAvatarVisuals();
                UpdateProfileCountersAndValidation();
                _ = LoadProfileAvatarPreviewAsync(gen, identity, profile.AvatarETag);
            }
        }
        catch (Exception ex)
        {
            if (gen == _profileLoadGeneration)
            {
                ShowProfileStatus($"Failed to load profile: {ex.Message}", isError: true);
            }
        }
        finally
        {
            if (gen == _profileLoadGeneration)
            {
                SetProfileBusy(false);
            }
        }
    }

    private async Task LoadProfileAvatarPreviewAsync(int generation, string identity, string? knownETag)
    {
        if (LoadAvatarAsync is null)
        {
            return;
        }

        try
        {
            byte[]? bytes = await LoadAvatarAsync(identity, knownETag, CancellationToken.None);
            if (generation != _profileLoadGeneration)
            {
                return;
            }

            if (bytes is not { Length: > 0 })
            {
                ProfileAvatarImageEllipse.Visibility = Visibility.Collapsed;
                ProfileAvatarFallbackCircle.Visibility = Visibility.Visible;
                return;
            }

            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(bytes);
            if (generation != _profileLoadGeneration)
            {
                return;
            }

            ProfileAvatarImageEllipse.Fill = new ImageBrush
            {
                ImageSource = bitmap,
                Stretch = Stretch.UniformToFill,
            };
            ProfileAvatarImageEllipse.Visibility = Visibility.Visible;
            ProfileAvatarFallbackCircle.Visibility = Visibility.Collapsed;
        }
        catch
        {
            if (generation == _profileLoadGeneration)
            {
                ProfileAvatarImageEllipse.Visibility = Visibility.Collapsed;
                ProfileAvatarFallbackCircle.Visibility = Visibility.Visible;
            }
        }
    }

    private void SyncProfileDraftsFromLoaded()
    {
        _isUpdatingControls = true;
        try
        {
            ProfileDisplayNameTextBox.Text = _loadedProfile?.DisplayName ?? _profileFallbackDisplayName;
            ProfileBioTextBox.Text = _loadedProfile?.Bio ?? string.Empty;
        }
        finally
        {
            _isUpdatingControls = false;
        }

        RenderProfileBioPreview();
    }

    private void UpdateProfileAvatarVisuals()
    {
        string effectiveName = !string.IsNullOrWhiteSpace(ProfileDisplayNameTextBox.Text)
            ? ProfileDisplayNameTextBox.Text.Trim()
            : (_loadedProfile?.DisplayName ?? _profileFallbackDisplayName);
        string seed = _profileIdentity ?? effectiveName;
        (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(seed);
        ProfileAvatarFallbackCircle.Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, r, g, b));
        ProfileAvatarInitialsText.Text = UserProfileValidation.GetInitials(effectiveName, _profileIdentity);
        ProfileRemoveAvatarButton.Visibility = _loadedProfile?.HasAvatar == true
            ? Visibility.Visible
            : Visibility.Collapsed;

        if (_loadedProfile?.HasAvatar == true && _profileIdentity is not null)
        {
            _ = LoadProfileAvatarPreviewAsync(_profileLoadGeneration, _profileIdentity, _loadedProfile.AvatarETag);
        }
        else
        {
            ProfileAvatarImageEllipse.Visibility = Visibility.Collapsed;
            ProfileAvatarFallbackCircle.Visibility = Visibility.Visible;
        }
    }

    private void UpdateProfileBioTabVisuals()
    {
        ApplySegmentedStyle(ProfileBioEditTabButton, !_profileBioPreviewMode);
        ApplySegmentedStyle(ProfileBioPreviewTabButton, _profileBioPreviewMode);
        ProfileBioTextBox.Visibility = _profileBioPreviewMode ? Visibility.Collapsed : Visibility.Visible;
        ProfileBioPreviewBorder.Visibility = _profileBioPreviewMode ? Visibility.Visible : Visibility.Collapsed;

        if (_profileBioPreviewMode)
        {
            RenderProfileBioPreview();
        }
    }

    private void RenderProfileBioPreview()
    {
        ProfileBioPreviewRichText.Blocks.Clear();
        string bio = (ProfileBioTextBox.Text ?? string.Empty).Trim();
        var paragraph = new Paragraph();
        if (bio.Length == 0)
        {
            paragraph.Inlines.Add(new Run
            {
                Text = "Nothing to preview.",
                Foreground = ResolveBrush("PrefSecondaryTextBrush", BrushFromArgb(0xA6, 0x8E, 0x8E, 0x93)),
            });
        }
        else
        {
            foreach ((string text, Uri? safeLink) in UserProfileValidation.SplitBioSegments(bio))
            {
                if (safeLink is not null)
                {
                    var link = new Hyperlink { NavigateUri = safeLink };
                    link.Inlines.Add(new Run { Text = text });
                    paragraph.Inlines.Add(link);
                }
                else
                {
                    paragraph.Inlines.Add(new Run { Text = text });
                }
            }
        }

        ProfileBioPreviewRichText.Blocks.Add(paragraph);
    }

    private void UpdateProfileCountersAndValidation()
    {
        int nameCount = UserProfileValidation.GetDisplayNameCharCount(ProfileDisplayNameTextBox.Text);
        int bioBytes = UserProfileValidation.GetBioUtf8ByteCount(ProfileBioTextBox.Text);

        Brush secondaryBrush = ResolveBrush("PrefSecondaryTextBrush", BrushFromArgb(0xA6, 0x8E, 0x8E, 0x93));
        Brush redBrush = ResolveBrush("PrefRedBrush", BrushFromArgb(0xFF, 0xFF, 0x45, 0x3A));

        ProfileDisplayNameCounterText.Text = string.Create(
            CultureInfo.InvariantCulture,
            $"{nameCount} / {UserProfileLimits.MaxDisplayNameLength}");
        ProfileDisplayNameCounterText.Foreground = nameCount > UserProfileLimits.MaxDisplayNameLength
            ? redBrush
            : secondaryBrush;

        ProfileBioByteCounterText.Text = string.Create(
            CultureInfo.InvariantCulture,
            $"{bioBytes} / {UserProfileLimits.MaxBioBytes} bytes");
        ProfileBioByteCounterText.Foreground = bioBytes > UserProfileLimits.MaxBioBytes
            ? redBrush
            : secondaryBrush;

        UserProfileValidationResult nameResult = UserProfileValidation.ValidateDisplayName(ProfileDisplayNameTextBox.Text);
        UserProfileValidationResult bioResult = UserProfileValidation.ValidateBio(ProfileBioTextBox.Text);
        string? validationError = !nameResult.IsValid
            ? nameResult.Message
            : (!bioResult.IsValid ? bioResult.Message : null);

        ProfileSaveButton.IsEnabled = !_isSavingProfile && validationError is null;
        if (validationError is not null)
        {
            ShowProfileStatus(validationError, isError: true);
        }
        else if (ProfileStatusBanner.Visibility == Visibility.Visible
            && ProfileStatusText.Foreground is SolidColorBrush scb
            && scb.Color == global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A))
        {
            ProfileStatusBanner.Visibility = Visibility.Collapsed;
        }
    }

    private void ProfileDraft_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        UpdateProfileDraftVisuals();
        UpdateProfileCountersAndValidation();
        if (_profileBioPreviewMode)
        {
            RenderProfileBioPreview();
        }
    }

    private void UpdateProfileDraftVisuals()
    {
        string effectiveName = !string.IsNullOrWhiteSpace(ProfileDisplayNameTextBox.Text)
            ? ProfileDisplayNameTextBox.Text.Trim()
            : (_loadedProfile?.DisplayName ?? _profileFallbackDisplayName);
        string seed = _profileIdentity ?? effectiveName;
        (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(seed);
        ProfileAvatarFallbackCircle.Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, r, g, b));
        ProfileAvatarInitialsText.Text = UserProfileValidation.GetInitials(effectiveName, _profileIdentity);
    }

    private void ProfileBioEditTabButton_Click(object sender, RoutedEventArgs e)
    {
        _profileBioPreviewMode = false;
        UpdateProfileBioTabVisuals();
    }

    private void ProfileBioPreviewTabButton_Click(object sender, RoutedEventArgs e)
    {
        _profileBioPreviewMode = true;
        UpdateProfileBioTabVisuals();
    }

    private void ProfileRevertButton_Click(object sender, RoutedEventArgs e)
    {
        SyncProfileDraftsFromLoaded();
        ProfileStatusBanner.Visibility = Visibility.Collapsed;
        UpdateProfileAvatarVisuals();
        UpdateProfileCountersAndValidation();
    }

    private async void ProfileSaveButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isSavingProfile || SaveProfileAsync is null)
        {
            return;
        }

        UserProfileValidationResult nameResult = UserProfileValidation.ValidateDisplayName(ProfileDisplayNameTextBox.Text);
        if (!nameResult.IsValid)
        {
            ShowProfileStatus(nameResult.Message ?? "Invalid display name.", isError: true);
            return;
        }

        UserProfileValidationResult bioResult = UserProfileValidation.ValidateBio(ProfileBioTextBox.Text);
        if (!bioResult.IsValid)
        {
            ShowProfileStatus(bioResult.Message ?? "Invalid bio.", isError: true);
            return;
        }

        SetProfileBusy(true);
        ProfileStatusBanner.Visibility = Visibility.Collapsed;
        try
        {
            UserProfile updated = await SaveProfileAsync(
                nameResult.NormalizedValue,
                bioResult.NormalizedValue,
                CancellationToken.None);
            _loadedProfile = updated;
            SyncProfileDraftsFromLoaded();
            UpdateProfileCountersAndValidation();
            ShowProfileStatus("Profile saved.", isError: false);
        }
        catch (Exception ex)
        {
            ShowProfileStatus(ex.Message, isError: true);
        }
        finally
        {
            SetProfileBusy(false);
        }
    }

    private async void ProfileChangeAvatarButton_Click(object sender, RoutedEventArgs e)
    {
        if (XamlRoot is null)
        {
            return;
        }

        try
        {
            var dialog = new AvatarCropDialog
            {
                XamlRoot = XamlRoot,
                WindowHandleProvider = WindowHandleProvider,
                UploadAvatarAsync = UploadAvatarAsync,
                RemoveAvatarAsync = RemoveAvatarAsync,
            };
            dialog.Configure(_loadedProfile?.HasAvatar == true);

            ContentDialogResult result = await dialog.ShowAsync();
            if (dialog.AvatarRemoved)
            {
                if (_loadedProfile is not null)
                {
                    _loadedProfile = _loadedProfile with { HasAvatar = false, AvatarETag = null, AvatarMimeType = null, AvatarSizeBytes = null };
                }

                ProfileAvatarSummaryText.Text = "Avatar removed.";
                UpdateProfileAvatarVisuals();
                ShowProfileStatus("Avatar removed.", isError: false);
                return;
            }

            if (result == ContentDialogResult.Primary && dialog.Result is { } cropResult)
            {
                if (cropResult.UploadResponse is { } upload)
                {
                    UserProfile baseline = _loadedProfile ?? new UserProfile(
                        UserId: _profileIdentity ?? upload.UserId,
                        DisplayName: string.IsNullOrWhiteSpace(ProfileDisplayNameTextBox.Text)
                            ? _profileFallbackDisplayName
                            : ProfileDisplayNameTextBox.Text.Trim(),
                        Bio: ProfileBioTextBox.Text ?? string.Empty);
                    _loadedProfile = baseline with
                    {
                        HasAvatar = true,
                        AvatarETag = upload.ETag,
                        AvatarMimeType = upload.ContentType,
                        AvatarSizeBytes = upload.SizeBytes,
                        UpdatedAt = upload.UpdatedAt,
                    };
                }

                string formatLabel = cropResult.MimeType.Equals("image/png", StringComparison.OrdinalIgnoreCase)
                    ? "PNG"
                    : "JPEG";
                ProfileAvatarSummaryText.Text = string.Create(
                    CultureInfo.InvariantCulture,
                    $"Uploaded {cropResult.Width}×{cropResult.Height} · {UserProfileValidation.FormatFileSize(cropResult.Data.Length)} {formatLabel}");
                UpdateProfileAvatarVisuals();
                ShowProfileStatus("Avatar updated.", isError: false);
            }
        }
        catch (Exception ex)
        {
            ShowProfileStatus($"Failed to update avatar: {ex.Message}", isError: true);
        }
    }

    private async void ProfileRemoveAvatarButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isSavingProfile || RemoveAvatarAsync is null)
        {
            return;
        }

        SetProfileBusy(true);
        ProfileStatusBanner.Visibility = Visibility.Collapsed;
        try
        {
            await RemoveAvatarAsync(CancellationToken.None);
            if (_loadedProfile is not null)
            {
                _loadedProfile = _loadedProfile with
                {
                    HasAvatar = false,
                    AvatarETag = null,
                    AvatarMimeType = null,
                    AvatarSizeBytes = null,
                };
            }

            ProfileAvatarSummaryText.Text = "Avatar removed.";
            UpdateProfileAvatarVisuals();
            ShowProfileStatus("Avatar removed.", isError: false);
        }
        catch (Exception ex)
        {
            ShowProfileStatus($"Failed to remove avatar: {ex.Message}", isError: true);
        }
        finally
        {
            SetProfileBusy(false);
        }
    }

    private void SetProfileBusy(bool busy)
    {
        _isSavingProfile = busy;
        ProfileBusyRing.IsActive = busy;
        ProfileBusyRing.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        ProfileSaveButton.IsEnabled = !busy;
        ProfileRevertButton.IsEnabled = !busy;
        ProfileChangeAvatarButton.IsEnabled = !busy;
        ProfileRemoveAvatarButton.IsEnabled = !busy;
    }

    private void ShowProfileStatus(string message, bool isError)
    {
        ProfileStatusBanner.Background = isError ? StatusErrorBgBrush : StatusSuccessBgBrush;
        ProfileStatusBanner.BorderBrush = isError ? StatusErrorBorderBrush : StatusSuccessBorderBrush;
        ProfileStatusText.Foreground = isError ? StatusErrorIconBrush : StatusSuccessIconBrush;
        ProfileStatusText.Text = message;
        ProfileStatusBanner.Visibility = Visibility.Visible;
    }

    private void PreferencesView_ActualThemeChanged(FrameworkElement sender, object args)
    {
        UpdateTabSelectionVisuals();
        UpdateTransmitModeVisuals();
        UpdateVadDetectionModeVisuals();
        UpdateProfileBioTabVisuals();
    }

    private void PreferencesView_Unloaded(object sender, RoutedEventArgs e)
    {
        _refreshCts?.Cancel();
        _refreshCts?.Dispose();
        _refreshCts = null;
    }

    private void PopulateDefaultDevicePickers()
    {
        UpdateInputDevices([], null);
        UpdateOutputDevices([], null);
    }

    private void TabButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string tag } && Enum.TryParse(tag, out PreferencesTab tab))
        {
            SelectTab(tab);
        }
    }

    private void OpenAboutButton_Click(object sender, RoutedEventArgs e)
    {
        SelectTab(PreferencesTab.About);
    }

    private async void RefreshDevicesButton_Click(object sender, RoutedEventArgs e)
    {
        await TriggerRefreshDevicesAsync();
    }

    /// <summary>Updates Opus bitrate, Hi-Res Audio, post-VAD AGC, and profile controls without firing change events.</summary>
    public void SetAudioQuality(
        uint bitrateBps,
        bool hiResAudioEnabled,
        bool autoGainControlEnabled,
        AudioQualityProfile? profile = null)
    {
        uint clamped = bitrateBps == 0
            ? AudioQualityDefaults.DefaultBitrateBps
            : AudioQualityDefaults.ClampBitrateBps(bitrateBps);
        AudioQualityProfile resolvedProfile = profile ?? AudioQualityDefaults.InferProfile(clamped, hiResAudioEnabled);
        uint kbps = (uint)Math.Round(clamped / 1_000.0);

        _isUpdatingControls = true;
        try
        {
            _audioQualityProfile = resolvedProfile;
            _audioBitrateBps = clamped;
            _hiResAudioEnabled = hiResAudioEnabled;
            _autoGainControlEnabled = autoGainControlEnabled;

            SelectAudioProfile(resolvedProfile);
            PopulateAudioBitratePicker(clamped);
            CustomBitrateSlider.Value = kbps;
            CustomBitrateValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{kbps} kbps");
            HiResAudioToggle.IsOn = hiResAudioEnabled;
            AutoGainControlToggle.IsOn = autoGainControlEnabled;
            VoiceEnhancementCard.SetHiResMode(hiResAudioEnabled);
            VoiceEnhancementCard.SetPostVadAgcEnabled(autoGainControlEnabled);
            UpdateAudioQualityVisuals();
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    private void PopulateAudioProfilePicker(AudioQualityProfile selectedProfile)
    {
        _profileItems.Clear();
        AudioQualityProfile[] profiles =
        [
            AudioQualityProfile.LowBandwidth,
            AudioQualityProfile.Voice,
            AudioQualityProfile.MusicHiFi,
            AudioQualityProfile.Custom,
        ];
        int selectedIndex = 1;
        for (int i = 0; i < profiles.Length; i++)
        {
            AudioQualityProfile p = profiles[i];
            _profileItems.Add(new ProfilePickerItem(p, AudioQualityDefaults.FormatProfileLabel(p)));
            if (p == selectedProfile)
            {
                selectedIndex = i;
            }
        }

        AudioProfileComboBox.ItemsSource = null;
        AudioProfileComboBox.ItemsSource = _profileItems;
        AudioProfileComboBox.SelectedIndex = selectedIndex;
    }

    private void SelectAudioProfile(AudioQualityProfile profile)
    {
        if (_profileItems.Count == 0)
        {
            PopulateAudioProfilePicker(profile);
            return;
        }

        for (int i = 0; i < _profileItems.Count; i++)
        {
            if (_profileItems[i].Profile == profile)
            {
                AudioProfileComboBox.SelectedIndex = i;
                return;
            }
        }
    }

    private void PopulateAudioBitratePicker(uint selectedBitrateBps)
    {
        IReadOnlyList<uint> tiers = AudioQualityDefaults.SelectableBitrateTiersBps(selectedBitrateBps);
        _bitrateItems.Clear();
        int selectedIndex = 0;
        for (int i = 0; i < tiers.Count; i++)
        {
            uint bps = tiers[i];
            _bitrateItems.Add(new BitratePickerItem(bps, AudioQualityDefaults.FormatBitrateTierLabel(bps)));
            if (bps == selectedBitrateBps)
            {
                selectedIndex = i;
            }
        }

        AudioBitrateComboBox.ItemsSource = null;
        AudioBitrateComboBox.ItemsSource = _bitrateItems;
        AudioBitrateComboBox.SelectedIndex = selectedIndex;
    }

    private void UpdateAudioQualityVisuals()
    {
        AutoGainControlToggle.IsEnabled = !_hiResAudioEnabled;
        AutoGainControlDescriptionText.Text = _hiResAudioEnabled
            ? "Automatically bypassed in Hi-Res Audio mode to preserve full dynamic range."
            : "Applies speech-only gain leveling after the VAD gate so continuous speech never decays below threshold. Pre-VAD capture AGC is always off.";
        bool effectiveAgc = !_hiResAudioEnabled && _autoGainControlEnabled;
        AudioQualitySummaryText.Text = AudioQualityDefaults.FormatEffectiveSummary(
            _audioQualityProfile,
            _audioBitrateBps,
            _hiResAudioEnabled,
            effectiveAgc);
    }

    private void AudioProfileComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        if (AudioProfileComboBox.SelectedItem is ProfilePickerItem item && item.Profile != _audioQualityProfile)
        {
            _audioQualityProfile = item.Profile;
            UpdateAudioQualityVisuals();
            AudioProfileChanged?.Invoke(this, item.Profile);
        }
    }

    private void AudioBitrateComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        if (AudioBitrateComboBox.SelectedItem is BitratePickerItem item)
        {
            uint bps = AudioQualityDefaults.ClampBitrateBps(item.BitrateBps);
            if (bps == _audioBitrateBps)
            {
                return;
            }

            uint kbps = (uint)Math.Round(bps / 1_000.0);
            _isUpdatingControls = true;
            try
            {
                _audioBitrateBps = bps;
                _audioQualityProfile = AudioQualityDefaults.InferProfile(bps, _hiResAudioEnabled);
                SelectAudioProfile(_audioQualityProfile);
                CustomBitrateSlider.Value = kbps;
                CustomBitrateValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{kbps} kbps");
                UpdateAudioQualityVisuals();
            }
            finally
            {
                _isUpdatingControls = false;
            }

            AudioBitrateChanged?.Invoke(this, bps);
        }
    }

    private void CustomBitrateSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        uint kbps = (uint)Math.Clamp(Math.Round(e.NewValue), 12, 510);
        uint bps = AudioQualityDefaults.ClampBitrateBps(kbps * 1_000u);
        if (bps == _audioBitrateBps)
        {
            return;
        }

        _isUpdatingControls = true;
        try
        {
            _audioBitrateBps = bps;
            _audioQualityProfile = AudioQualityDefaults.InferProfile(bps, _hiResAudioEnabled);
            SelectAudioProfile(_audioQualityProfile);
            PopulateAudioBitratePicker(bps);
            CustomBitrateValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{kbps} kbps");
            UpdateAudioQualityVisuals();
        }
        finally
        {
            _isUpdatingControls = false;
        }

        AudioBitrateChanged?.Invoke(this, bps);
    }

    private void HiResAudioToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        _isUpdatingControls = true;
        try
        {
            _hiResAudioEnabled = HiResAudioToggle.IsOn;
            _audioQualityProfile = AudioQualityDefaults.InferProfile(_audioBitrateBps, _hiResAudioEnabled);
            SelectAudioProfile(_audioQualityProfile);
            VoiceEnhancementCard.SetHiResMode(_hiResAudioEnabled);
            UpdateAudioQualityVisuals();
        }
        finally
        {
            _isUpdatingControls = false;
        }

        HiResAudioChanged?.Invoke(this, _hiResAudioEnabled);
    }

    private void AutoGainControlToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        _autoGainControlEnabled = AutoGainControlToggle.IsOn;
        VoiceEnhancementCard.SetPostVadAgcEnabled(_autoGainControlEnabled);
        UpdateAudioQualityVisuals();
        AutoGainControlChanged?.Invoke(this, _autoGainControlEnabled);
    }

    private void InputDeviceComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        if (InputDeviceComboBox.SelectedItem is DevicePickerItem item)
        {
            string? selected = AudioDeviceInfo.IsSystemDefaultSelection(item.DeviceId) ? null : item.DeviceId;
            InputDeviceSelected?.Invoke(this, selected);
        }
    }

    private void OutputDeviceComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        if (OutputDeviceComboBox.SelectedItem is DevicePickerItem item)
        {
            string? selected = AudioDeviceInfo.IsSystemDefaultSelection(item.DeviceId) ? null : item.DeviceId;
            OutputDeviceSelected?.Invoke(this, selected);
        }
    }

    private void TransmitModeButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string tag } || !Enum.TryParse(tag, out PreferencesTransmitMode mode))
        {
            return;
        }

        if (_transmitMode == mode)
        {
            return;
        }

        _transmitMode = mode;
        UpdateTransmitModeVisuals();
        TransmitModeChanged?.Invoke(this, mode);
    }

    private void VadDetectionModeButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string tag } || !Enum.TryParse(tag, out PreferencesVadDetectionMode mode))
        {
            return;
        }

        if (_vadDetectionMode == mode)
        {
            return;
        }

        _vadDetectionMode = mode;
        UpdateVadDetectionModeVisuals();
        RaiseVadThresholdsChanged();
    }

    private void VadLowerSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        float requestedLower = (float)(e.NewValue / 100.0);
        float adjustedUpper = Math.Max(_vadUpperThreshold, requestedLower + VadMeterZones.MinThresholdGap);
        (float safeLower, float safeUpper) = VadMeterZones.NormalizeThresholds(requestedLower, adjustedUpper);

        _isUpdatingControls = true;
        try
        {
            _vadLowerThreshold = safeLower;
            _vadUpperThreshold = safeUpper;
            VadLowerSlider.Value = Math.Round(safeLower * 100.0);
            VadUpperSlider.Value = Math.Round(safeUpper * 100.0);
        }
        finally
        {
            _isUpdatingControls = false;
        }

        UpdateVadNumericReadouts();
        UpdateVadMeterVisuals();
        RaiseVadThresholdsChanged();
    }

    private void VadUpperSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        float requestedUpper = (float)(e.NewValue / 100.0);
        float adjustedLower = Math.Min(_vadLowerThreshold, requestedUpper - VadMeterZones.MinThresholdGap);
        (float safeLower, float safeUpper) = VadMeterZones.NormalizeThresholds(adjustedLower, requestedUpper);

        _isUpdatingControls = true;
        try
        {
            _vadLowerThreshold = safeLower;
            _vadUpperThreshold = safeUpper;
            VadLowerSlider.Value = Math.Round(safeLower * 100.0);
            VadUpperSlider.Value = Math.Round(safeUpper * 100.0);
        }
        finally
        {
            _isUpdatingControls = false;
        }

        UpdateVadNumericReadouts();
        UpdateVadMeterVisuals();
        RaiseVadThresholdsChanged();
    }

    private void VadHoldSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        _vadHoldMilliseconds = Math.Clamp((int)Math.Round(e.NewValue), 0, 300);
        UpdateVadNumericReadouts();
        RaiseVadThresholdsChanged();
    }

    private void VadMeterHost_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateVadMeterVisuals();
    }

    private void ShowVadTutorialButton_Click(object sender, RoutedEventArgs e)
    {
        VadTutorialRequested?.Invoke(this, EventArgs.Empty);
    }

    private void ChangePttHotkeyButton_Click(object sender, RoutedEventArgs e)
    {
        PttHotkeyChangeRequested?.Invoke(this, EventArgs.Empty);
    }

    private void ResetPttHotkeyButton_Click(object sender, RoutedEventArgs e)
    {
        PttHotkeyResetRequested?.Invoke(this, EventArgs.Empty);
    }

    private void LoopbackOffButton_Click(object sender, RoutedEventArgs e) =>
        LoopbackModeChanged?.Invoke(this, LoopbackMode.Off);

    private void LoopbackLocalButton_Click(object sender, RoutedEventArgs e) =>
        LoopbackModeChanged?.Invoke(this, LoopbackMode.Local);

    private void LoopbackServerButton_Click(object sender, RoutedEventArgs e) =>
        LoopbackModeChanged?.Invoke(this, LoopbackMode.Server);

    private void LoopbackStopButton_Click(object sender, RoutedEventArgs e) =>
        LoopbackStopRequested?.Invoke(this, EventArgs.Empty);

    private void LoopbackGainSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingControls || _syncingLoopbackGain)
        {
            return;
        }

        LoopbackGainChanged?.Invoke(this, LoopbackDefaults.ClampGain(e.NewValue));
    }

    private void MasterVolumeSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        double normalized = NormalizeMasterVolume(e.NewValue / 100.0);
        int percent = (int)Math.Round(normalized * 100.0);

        _isUpdatingControls = true;
        try
        {
            if (Math.Abs(MasterVolumeSlider.Value - percent) >= 0.5)
            {
                MasterVolumeSlider.Value = percent;
            }

            MasterVolumeValueText.Text = $"{percent}%";
        }
        finally
        {
            _isUpdatingControls = false;
        }

        MasterOutputVolumeChanged?.Invoke(this, normalized);
    }

    private void ResetMasterVolumeButton_Click(object sender, RoutedEventArgs e)
    {
        SetMasterOutputVolume(1.0);
        MasterOutputVolumeChanged?.Invoke(this, 1.0);
    }

    private void NotificationToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        NotificationPreferencesChanged?.Invoke(
            this,
            new NotificationPreferencesSnapshot(
                UserJoined: NotifyUserJoinToggle.IsOn,
                UserLeft: NotifyUserLeaveToggle.IsOn,
                ChatMention: NotifyChatMentionToggle.IsOn,
                MutedAlert: NotifyMutedAlertToggle.IsOn,
                ConnectionLost: NotifyConnectionLostToggle.IsOn,
                PushToTalkSoundCue: NotifyPttCueToggle.IsOn));
    }

    private void LogLevelComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        if (LogLevelComboBox.SelectedItem is ComboBoxItem { Tag: string tag }
            && Enum.TryParse(tag, out PreferencesLogLevel level))
        {
            LogLevelChanged?.Invoke(this, level);
        }
    }

    private void OpenLogFolderButton_Click(object sender, RoutedEventArgs e)
    {
        if (OpenLogFolderRequested is not null)
        {
            OpenLogFolderRequested.Invoke(this, EventArgs.Empty);
            return;
        }

        try
        {
            Directory.CreateDirectory(_logFolderPath);
            Process.Start(new ProcessStartInfo
            {
                FileName = _logFolderPath,
                UseShellExecute = true,
            });
        }
        catch (Exception ex)
        {
            SetDeviceStatus($"Unable to open log folder: {ex.Message}", isError: true);
        }
    }

    private void GeneralControl_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        RaiseGeneralPreferencesChanged();
    }

    private void GeneralCheckBox_Changed(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingControls)
        {
            return;
        }

        RaiseGeneralPreferencesChanged();
    }

    private void RaiseGeneralPreferencesChanged()
    {
        string language = (LanguageComboBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "system";
        string appearance = (AppearanceComboBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "system";

        GeneralPreferencesChanged?.Invoke(
            this,
            new GeneralPreferencesSnapshot(
                LanguageCode: language,
                Appearance: appearance,
                ShowHiddenChannels: ShowHiddenChannelsCheckBox.IsChecked == true,
                MinimizeToTray: MinimizeToTrayCheckBox.IsChecked == true,
                ConfirmBeforeDisconnect: ConfirmDisconnectCheckBox.IsChecked == true));
    }

    private void RaiseVadThresholdsChanged()
    {
        VadThresholdsChanged?.Invoke(
            this,
            new VadThresholdsChangedEventArgs(
                _vadLowerThreshold,
                _vadUpperThreshold,
                _vadHoldMilliseconds,
                _vadDetectionMode));
    }

    private void UpdateTabSelectionVisuals()
    {
        GeneralPanel.Visibility = _selectedTab == PreferencesTab.General ? Visibility.Visible : Visibility.Collapsed;
        ProfilePanel.Visibility = _selectedTab == PreferencesTab.Profile ? Visibility.Visible : Visibility.Collapsed;
        InputPanel.Visibility = _selectedTab == PreferencesTab.Input ? Visibility.Visible : Visibility.Collapsed;
        OutputPanel.Visibility = _selectedTab == PreferencesTab.Output ? Visibility.Visible : Visibility.Collapsed;
        NotificationsPanel.Visibility = _selectedTab == PreferencesTab.Notifications ? Visibility.Visible : Visibility.Collapsed;
        LoggingPanel.Visibility = _selectedTab == PreferencesTab.Logging ? Visibility.Visible : Visibility.Collapsed;
        AboutPanel.Visibility = _selectedTab == PreferencesTab.About ? Visibility.Visible : Visibility.Collapsed;

        ApplyTabStyle(GeneralTabButton, GeneralTabIcon, GeneralTabLabel, _selectedTab == PreferencesTab.General);
        ApplyTabStyle(ProfileTabButton, ProfileTabIcon, ProfileTabLabel, _selectedTab == PreferencesTab.Profile);
        ApplyTabStyle(InputTabButton, InputTabIcon, InputTabLabel, _selectedTab == PreferencesTab.Input);
        ApplyTabStyle(OutputTabButton, OutputTabIcon, OutputTabLabel, _selectedTab == PreferencesTab.Output);
        ApplyTabStyle(NotificationsTabButton, NotificationsTabIcon, NotificationsTabLabel, _selectedTab == PreferencesTab.Notifications);
        ApplyTabStyle(LoggingTabButton, LoggingTabIcon, LoggingTabLabel, _selectedTab == PreferencesTab.Logging);
        ApplyTabStyle(AboutTabButton, AboutTabIcon, AboutTabLabel, _selectedTab == PreferencesTab.About);

        if (_selectedTab == PreferencesTab.Profile && _profileCanEdit && _loadedProfile is null)
        {
            _ = RefreshProfileFromServerAsync();
        }
    }

    private void ApplyTabStyle(Button button, FontIcon icon, TextBlock label, bool isSelected)
    {
        Brush selectedBg = ResolveBrush("PrefTabSelectedBgBrush", BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF));
        Brush selectedBorder = ResolveBrush("PrefTabSelectedBorderBrush", BrushFromArgb(0x33, 0xFF, 0xFF, 0xFF));
        Brush accentBrush = ResolveBrush("PrefAccentBlueBrush", BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF));
        Brush mutedBrush = ResolveBrush("PrefSecondaryTextBrush", BrushFromArgb(0xA6, 0x8E, 0x8E, 0x93));

        button.Background = isSelected ? selectedBg : TransparentBrush;
        button.BorderBrush = isSelected ? selectedBorder : TransparentBrush;
        icon.Foreground = isSelected ? accentBrush : mutedBrush;
        label.Foreground = isSelected ? accentBrush : mutedBrush;
    }

    private void UpdateTransmitModeVisuals()
    {
        ApplySegmentedStyle(TransmitVadButton, _transmitMode == PreferencesTransmitMode.VoiceActivity);
        ApplySegmentedStyle(TransmitPttButton, _transmitMode == PreferencesTransmitMode.PushToTalk);
        ApplySegmentedStyle(TransmitContinuousButton, _transmitMode == PreferencesTransmitMode.Continuous);

        VadSettingsSection.Visibility = _transmitMode == PreferencesTransmitMode.VoiceActivity
            ? Visibility.Visible
            : Visibility.Collapsed;
        PttSettingsSection.Visibility = _transmitMode == PreferencesTransmitMode.PushToTalk
            ? Visibility.Visible
            : Visibility.Collapsed;
        ContinuousModeNotice.Visibility = _transmitMode == PreferencesTransmitMode.Continuous
            ? Visibility.Visible
            : Visibility.Collapsed;
    }

    private void UpdateVadDetectionModeVisuals()
    {
        ApplySegmentedStyle(VadAmplitudeButton, _vadDetectionMode == PreferencesVadDetectionMode.Amplitude);
        ApplySegmentedStyle(VadSnrButton, _vadDetectionMode == PreferencesVadDetectionMode.SignalToNoise);
    }

    private void ApplySegmentedStyle(Button button, bool isSelected)
    {
        Brush accentBrush = ResolveBrush("PrefAccentBlueBrush", BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF));
        Brush mutedBrush = ResolveBrush("PrefSecondaryTextBrush", BrushFromArgb(0xA6, 0x8E, 0x8E, 0x93));

        button.Background = isSelected ? accentBrush : TransparentBrush;
        button.Foreground = isSelected ? WhiteBrush : mutedBrush;
    }

    private void UpdateVadNumericReadouts()
    {
        VadLowerValueText.Text = $"{AudioMeterModel.FormatDbfs(_vadLowerThreshold)} ({(int)Math.Round(_vadLowerThreshold * 100f)}%)";
        VadUpperValueText.Text = $"{AudioMeterModel.FormatDbfs(_vadUpperThreshold)} ({(int)Math.Round(_vadUpperThreshold * 100f)}%)";
        VadHoldValueText.Text = $"{_vadHoldMilliseconds}ms";
    }

    private void UpdateVadMeterVisuals()
    {
        double width = VadMeterHost.ActualWidth;
        double safeWidth = double.IsFinite(width) && width > 0 ? width : 0;
        VadMeterZones zones = VadMeterZones.Compute(_currentInputLevel, _vadLowerThreshold, _vadUpperThreshold, safeWidth);

        if (Math.Abs(_lastBgLowerThreshold - (float)zones.ClampedLower) > 0.0005f
            || Math.Abs(_lastBgUpperThreshold - (float)zones.ClampedUpper) > 0.0005f
            || float.IsNaN(_lastBgLowerThreshold))
        {
            _lastBgLowerThreshold = (float)zones.ClampedLower;
            _lastBgUpperThreshold = (float)zones.ClampedUpper;
            VadBgRedCol.Width = new GridLength(Math.Max(zones.ClampedLower, 0.001), GridUnitType.Star);
            VadBgYellowCol.Width = new GridLength(Math.Max(zones.ClampedUpper - zones.ClampedLower, 0.001), GridUnitType.Star);
            VadBgGreenCol.Width = new GridLength(Math.Max(1.0 - zones.ClampedUpper, 0.001), GridUnitType.Star);
        }

        string levelLabel = $"{AudioMeterModel.FormatDbfs(_currentInputLevel, showInfinityAtFloor: true)} ({zones.Percentage}%)";
        VadLevelPercentText.Text = _isMutedMonitor
            ? $"{levelLabel} · Muted (local only)"
            : levelLabel;

        if (safeWidth <= 0)
        {
            return;
        }

        VadRedFill.Width = zones.RedFillWidth;
        Canvas.SetLeft(VadRedFill, 0);

        VadYellowFill.Width = zones.YellowFillWidth;
        Canvas.SetLeft(VadYellowFill, zones.LowerX);

        VadGreenFill.Width = zones.GreenFillWidth;
        Canvas.SetLeft(VadGreenFill, zones.UpperX);

        double maxMarkerX = Math.Max(0, safeWidth - 2);
        Canvas.SetLeft(VadLowerMarker, Math.Clamp(zones.LowerX - 1, 0, maxMarkerX));
        Canvas.SetLeft(VadUpperMarker, Math.Clamp(zones.UpperX - 1, 0, maxMarkerX));
    }

    private Brush ResolveBrush(string resourceKey, Brush fallback)
    {
        string themeKey = ActualTheme == ElementTheme.Light ? "Light" : "Default";
        if (Resources.ThemeDictionaries.TryGetValue(themeKey, out object? themeDictObj)
            && themeDictObj is ResourceDictionary themeDict
            && themeDict.TryGetValue(resourceKey, out object? themeValue)
            && themeValue is Brush themeBrush)
        {
            return themeBrush;
        }

        if (Resources.TryGetValue(resourceKey, out object? value) && value is Brush brush)
        {
            return brush;
        }

        if (Application.Current?.Resources.TryGetValue(resourceKey, out object? appValue) == true && appValue is Brush appBrush)
        {
            return appBrush;
        }

        return fallback;
    }

    private static void ApplyBanner(
        Border banner,
        FontIcon icon,
        TextBlock textBlock,
        string message,
        Brush background,
        Brush border,
        Brush iconForeground,
        string glyph)
    {
        banner.Background = background;
        banner.BorderBrush = border;
        icon.Foreground = iconForeground;
        icon.Glyph = glyph;
        textBlock.Text = message;
        banner.Visibility = Visibility.Visible;
    }

    private static int FindSelectedIndex(IReadOnlyList<DevicePickerItem> items, string? selectedDeviceId)
    {
        if (AudioDeviceInfo.IsSystemDefaultSelection(selectedDeviceId))
        {
            return 0;
        }

        for (int i = 0; i < items.Count; i++)
        {
            if (string.Equals(items[i].DeviceId, selectedDeviceId, StringComparison.Ordinal))
            {
                return i;
            }
        }

        return 0;
    }

    private static string FormatDeviceCount(int count, string singular, string plural) =>
        count switch
        {
            0 => "System Default only",
            1 => $"1 {singular}",
            _ => $"{count} {plural}",
        };

    private static double NormalizeMasterVolume(double raw)
    {
        if (!double.IsFinite(raw))
        {
            return 1.0;
        }

        double clamped = Math.Clamp(raw, MinMasterVolume, MaxMasterVolume);
        return Math.Abs(clamped - 1.0) <= OutputVolumeSnapWindow ? 1.0 : clamped;
    }

    private static void SelectComboItemByTag(ComboBox comboBox, string? tag)
    {
        if (string.IsNullOrWhiteSpace(tag))
        {
            comboBox.SelectedIndex = 0;
            return;
        }

        for (int i = 0; i < comboBox.Items.Count; i++)
        {
            if (comboBox.Items[i] is ComboBoxItem { Tag: string itemTag }
                && string.Equals(itemTag, tag, StringComparison.OrdinalIgnoreCase))
            {
                comboBox.SelectedIndex = i;
                return;
            }
        }

        comboBox.SelectedIndex = 0;
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));

    private sealed record DevicePickerItem(string DeviceId, string DisplayName)
    {
        public override string ToString() => DisplayName;
    }

    private sealed record ProfilePickerItem(AudioQualityProfile Profile, string DisplayName)
    {
        public override string ToString() => DisplayName;
    }

    private sealed record BitratePickerItem(uint BitrateBps, string DisplayName)
    {
        public override string ToString() => DisplayName;
    }
}
