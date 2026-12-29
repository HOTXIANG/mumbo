using System;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using WinRtAudioDeviceRole = global::Windows.Media.Devices.AudioDeviceRole;
using WinRtDeviceInformation = global::Windows.Devices.Enumeration.DeviceInformation;
using WinRtDeviceInformationCollection = global::Windows.Devices.Enumeration.DeviceInformationCollection;
using WinRtDeviceInformationUpdate = global::Windows.Devices.Enumeration.DeviceInformationUpdate;
using WinRtDeviceWatcher = global::Windows.Devices.Enumeration.DeviceWatcher;
using WinRtDeviceWatcherStatus = global::Windows.Devices.Enumeration.DeviceWatcherStatus;
using WinRtMediaDevice = global::Windows.Media.Devices.MediaDevice;

namespace Mumbo.Windows.Services;

/// <summary>
/// WinRT-backed Windows audio device enumerator and endpoint change watcher using
/// <see cref="WinRtDeviceInformation"/> and <see cref="WinRtMediaDevice"/>.
/// Acts as an OS-level fallback/enrichment source when native <c>mumbo_voice</c>
/// enumeration returns empty lists or fails on COM initialization.
/// </summary>
public sealed class WindowsAudioDeviceService : IAudioDeviceEnumerator, IDisposable
{
    private const string MmDevApiPrefix = "MMDEVAPI#";

    private readonly object _sync = new();
    private WinRtDeviceWatcher? _captureWatcher;
    private WinRtDeviceWatcher? _renderWatcher;
    private bool _captureEnumerationCompleted;
    private bool _renderEnumerationCompleted;
    private int _preferredAudioRole = (int)AudioRole.NonDuckingMedia;
    private bool _disposed;

    public WindowsAudioDeviceService(bool autoStartWatching = false)
    {
        if (autoStartWatching)
        {
            StartWatching();
        }
    }

    /// <summary>Raised when audio capture or render endpoints are added, removed, or updated.</summary>
    public event EventHandler? DevicesChanged;

    /// <summary>Whether the WinRT audio endpoint watchers are currently active.</summary>
    public bool IsWatching
    {
        get
        {
            lock (_sync)
            {
                return !_disposed && (_captureWatcher is not null || _renderWatcher is not null);
            }
        }
    }

    /// <summary>
    /// Starts WinRT <see cref="WinRtDeviceWatcher"/> instances for audio capture and render
    /// endpoints. Calling this when already watching is a safe no-op.
    /// </summary>
    public void StartWatching()
    {
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (_captureWatcher is not null || _renderWatcher is not null)
            {
                return;
            }

            WinRtDeviceWatcher captureWatcher = WinRtDeviceInformation.CreateWatcher(
                WinRtMediaDevice.GetAudioCaptureSelector());
            WinRtDeviceWatcher renderWatcher = WinRtDeviceInformation.CreateWatcher(
                WinRtMediaDevice.GetAudioRenderSelector());

            _captureEnumerationCompleted = false;
            _renderEnumerationCompleted = false;

            captureWatcher.Added += OnCaptureDeviceAdded;
            captureWatcher.Removed += OnCaptureDeviceRemoved;
            captureWatcher.Updated += OnCaptureDeviceUpdated;
            captureWatcher.EnumerationCompleted += OnCaptureEnumerationCompleted;

            renderWatcher.Added += OnRenderDeviceAdded;
            renderWatcher.Removed += OnRenderDeviceRemoved;
            renderWatcher.Updated += OnRenderDeviceUpdated;
            renderWatcher.EnumerationCompleted += OnRenderEnumerationCompleted;

            try
            {
                captureWatcher.Start();
                renderWatcher.Start();
                _captureWatcher = captureWatcher;
                _renderWatcher = renderWatcher;
            }
            catch
            {
                DetachAndStopWatcher(captureWatcher, isCapture: true);
                DetachAndStopWatcher(renderWatcher, isCapture: false);
                throw;
            }
        }
    }

    /// <summary>
    /// Stops and unsubscribes active WinRT <see cref="WinRtDeviceWatcher"/> instances.
    /// </summary>
    public void StopWatching()
    {
        WinRtDeviceWatcher? captureWatcher;
        WinRtDeviceWatcher? renderWatcher;

        lock (_sync)
        {
            captureWatcher = _captureWatcher;
            renderWatcher = _renderWatcher;
            _captureWatcher = null;
            _renderWatcher = null;
            _captureEnumerationCompleted = false;
            _renderEnumerationCompleted = false;
        }

        if (captureWatcher is not null)
        {
            DetachAndStopWatcher(captureWatcher, isCapture: true);
        }

        if (renderWatcher is not null)
        {
            DetachAndStopWatcher(renderWatcher, isCapture: false);
        }
    }

    /// <summary>Gets or sets the audio role used to order default capture/render endpoint lookups.</summary>
    public AudioRole PreferredAudioRole
    {
        get => (AudioRole)Volatile.Read(ref _preferredAudioRole);
        set => Interlocked.Exchange(ref _preferredAudioRole, (int)value);
    }

    public void SetPreferredAudioRole(AudioRole role) => PreferredAudioRole = role;

    public string? ResolveDefaultInputDeviceId(AudioRole role) =>
        TryGetDefaultDeviceId(WinRtMediaDevice.GetDefaultAudioCaptureId, role);

    public string? ResolveDefaultOutputDeviceId(AudioRole role) =>
        TryGetDefaultDeviceId(WinRtMediaDevice.GetDefaultAudioRenderId, role);

    public Task<AudioDeviceList> EnumerateDevicesAsync(
        AudioRole audioRole,
        CancellationToken cancellationToken = default)
    {
        SetPreferredAudioRole(audioRole);
        return EnumerateDevicesAsync(cancellationToken);
    }

    /// <summary>
    /// Asynchronously enumerates enabled Windows audio capture (microphone) and render
    /// (speaker/headset) endpoints via WinRT <see cref="WinRtDeviceInformation.FindAllAsync(string)"/>.
    /// </summary>
    public async Task<AudioDeviceList> EnumerateDevicesAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        AudioRole activeRole = PreferredAudioRole;

        WinRtDeviceInformationCollection captureCollection = await WinRtDeviceInformation
            .FindAllAsync(WinRtMediaDevice.GetAudioCaptureSelector())
            .AsTask(cancellationToken)
            .ConfigureAwait(false);

        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        WinRtDeviceInformationCollection renderCollection = await WinRtDeviceInformation
            .FindAllAsync(WinRtMediaDevice.GetAudioRenderSelector())
            .AsTask(cancellationToken)
            .ConfigureAwait(false);

        string? defaultCaptureId = TryGetDefaultDeviceId(WinRtMediaDevice.GetDefaultAudioCaptureId, activeRole);
        string? defaultRenderId = TryGetDefaultDeviceId(WinRtMediaDevice.GetDefaultAudioRenderId, activeRole);

        IReadOnlyList<AudioDeviceInfo> inputs = MapDevices(captureCollection, "input", defaultCaptureId);
        IReadOnlyList<AudioDeviceInfo> outputs = MapDevices(renderCollection, "output", defaultRenderId);
        return new AudioDeviceList(Inputs: inputs, Outputs: outputs);
    }

    public void Dispose()
    {
        WinRtDeviceWatcher? captureWatcher;
        WinRtDeviceWatcher? renderWatcher;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            captureWatcher = _captureWatcher;
            renderWatcher = _renderWatcher;
            _captureWatcher = null;
            _renderWatcher = null;
            _captureEnumerationCompleted = false;
            _renderEnumerationCompleted = false;
        }

        if (captureWatcher is not null)
        {
            DetachAndStopWatcher(captureWatcher, isCapture: true);
        }

        if (renderWatcher is not null)
        {
            DetachAndStopWatcher(renderWatcher, isCapture: false);
        }
    }

    /// <summary>
    /// Normalizes a WinRT audio endpoint ID (for example
    /// <c>\\?\SWD#MMDEVAPI#{0.0.1.00000000}.{guid}#{interface}</c>) to the WASAPI MMDevice
    /// endpoint ID (<c>{0.0.1.00000000}.{guid}</c>) so selections match WebRTC CoreAudio IDs.
    /// </summary>
    internal static string NormalizeEndpointId(string rawId)
    {
        if (string.IsNullOrWhiteSpace(rawId))
        {
            return string.Empty;
        }

        string trimmed = rawId.Trim();
        int markerIndex = trimmed.IndexOf(MmDevApiPrefix, StringComparison.OrdinalIgnoreCase);
        if (markerIndex >= 0)
        {
            int start = markerIndex + MmDevApiPrefix.Length;
            int end = trimmed.IndexOf('#', start);
            string extracted = end >= 0 ? trimmed[start..end] : trimmed[start..];
            if (!string.IsNullOrWhiteSpace(extracted) && extracted.StartsWith('{'))
            {
                return extracted;
            }
        }

        return trimmed;
    }

    private static IReadOnlyList<AudioDeviceInfo> MapDevices(
        WinRtDeviceInformationCollection collection,
        string kind,
        string? defaultEndpointId)
    {
        var devices = new List<AudioDeviceInfo>(collection.Count);
        var seenIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (WinRtDeviceInformation info in collection)
        {
            if (!info.IsEnabled)
            {
                continue;
            }

            string normalizedId = NormalizeEndpointId(info.Id);
            if (string.IsNullOrWhiteSpace(normalizedId) || !seenIds.Add(normalizedId))
            {
                continue;
            }

            string name = string.IsNullOrWhiteSpace(info.Name) ? normalizedId : info.Name.Trim();
            bool isDefault = defaultEndpointId is not null
                ? string.Equals(normalizedId, defaultEndpointId, StringComparison.OrdinalIgnoreCase)
                : info.IsDefault;

            devices.Add(new AudioDeviceInfo(
                Id: normalizedId,
                Name: name,
                Kind: kind,
                Index: devices.Count,
                IsDefault: isDefault));
        }

        return devices.AsReadOnly();
    }

    internal static string? TryGetDefaultDeviceId(
        Func<WinRtAudioDeviceRole, string> getter,
        AudioRole role = AudioRole.NonDuckingMedia) =>
        AudioRoleDefaults.ResolveDefaultDeviceId(
            role,
            lookup => getter(lookup == AudioDeviceRoleLookup.Communications
                ? WinRtAudioDeviceRole.Communications
                : WinRtAudioDeviceRole.Default),
            NormalizeEndpointId);

    private void DetachAndStopWatcher(WinRtDeviceWatcher watcher, bool isCapture)
    {
        if (isCapture)
        {
            watcher.Added -= OnCaptureDeviceAdded;
            watcher.Removed -= OnCaptureDeviceRemoved;
            watcher.Updated -= OnCaptureDeviceUpdated;
            watcher.EnumerationCompleted -= OnCaptureEnumerationCompleted;
        }
        else
        {
            watcher.Added -= OnRenderDeviceAdded;
            watcher.Removed -= OnRenderDeviceRemoved;
            watcher.Updated -= OnRenderDeviceUpdated;
            watcher.EnumerationCompleted -= OnRenderEnumerationCompleted;
        }

        try
        {
            WinRtDeviceWatcherStatus status = watcher.Status;
            if (status is WinRtDeviceWatcherStatus.Started or WinRtDeviceWatcherStatus.EnumerationCompleted)
            {
                watcher.Stop();
            }
        }
        catch
        {
            // Ignore WinRT state-transition errors during stop/dispose.
        }
    }

    private void OnCaptureEnumerationCompleted(WinRtDeviceWatcher sender, object args)
    {
        lock (_sync)
        {
            if (!_disposed && ReferenceEquals(_captureWatcher, sender))
            {
                _captureEnumerationCompleted = true;
            }
        }
    }

    private void OnRenderEnumerationCompleted(WinRtDeviceWatcher sender, object args)
    {
        lock (_sync)
        {
            if (!_disposed && ReferenceEquals(_renderWatcher, sender))
            {
                _renderEnumerationCompleted = true;
            }
        }
    }

    private void OnCaptureDeviceAdded(WinRtDeviceWatcher sender, WinRtDeviceInformation args) =>
        RaiseIfCaptureReady(sender);

    private void OnCaptureDeviceRemoved(WinRtDeviceWatcher sender, WinRtDeviceInformationUpdate args) =>
        RaiseIfCaptureReady(sender);

    private void OnCaptureDeviceUpdated(WinRtDeviceWatcher sender, WinRtDeviceInformationUpdate args) =>
        RaiseIfCaptureReady(sender);

    private void OnRenderDeviceAdded(WinRtDeviceWatcher sender, WinRtDeviceInformation args) =>
        RaiseIfRenderReady(sender);

    private void OnRenderDeviceRemoved(WinRtDeviceWatcher sender, WinRtDeviceInformationUpdate args) =>
        RaiseIfRenderReady(sender);

    private void OnRenderDeviceUpdated(WinRtDeviceWatcher sender, WinRtDeviceInformationUpdate args) =>
        RaiseIfRenderReady(sender);

    private void RaiseIfCaptureReady(WinRtDeviceWatcher sender)
    {
        bool shouldRaise;
        lock (_sync)
        {
            shouldRaise = !_disposed && _captureEnumerationCompleted && ReferenceEquals(_captureWatcher, sender);
        }

        if (shouldRaise)
        {
            DevicesChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    private void RaiseIfRenderReady(WinRtDeviceWatcher sender)
    {
        bool shouldRaise;
        lock (_sync)
        {
            shouldRaise = !_disposed && _renderEnumerationCompleted && ReferenceEquals(_renderWatcher, sender);
        }

        if (shouldRaise)
        {
            DevicesChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    private void ThrowIfDisposed()
    {
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
        }
    }
}
