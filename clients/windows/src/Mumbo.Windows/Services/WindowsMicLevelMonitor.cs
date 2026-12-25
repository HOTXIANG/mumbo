using System.Runtime.InteropServices;

namespace Mumbo.Windows.Services;

/// <summary>
/// Zero-dependency Windows shared-mode microphone RMS level monitor backed by <c>winmm.dll</c>
/// (<c>waveInOpen</c> with <c>CALLBACK_EVENT</c> on a dedicated wait thread).
/// Never invokes <c>waveIn*</c> APIs inside a driver callback and safely falls back to <c>0f</c>
/// when no microphone is available or capture permission is denied.
/// </summary>
public sealed class WindowsMicLevelMonitor : IDisposable
{
    private const uint WaveMapper = 0xFFFF_FFFFu;
    private const ushort WaveFormatPcm = 1;
    private const uint CallbackEvent = 0x0005_0000u;
    private const int MmSysErrNoError = 0;
    private const uint WhdrDone = 0x0000_0001u;

    private const uint PreferredSampleRate = 48_000;
    private const uint FallbackSampleRate = 16_000;
    private const uint BufferDurationMs = 20; // 20 ms buffers (~50 Hz updates)
    private const ushort Channels = 1;
    private const ushort BitsPerSample = 16;
    private const int BufferCount = 4;
    private const float FloorDb = -55.0f;

    private readonly object _sync = new();
    private int _refCount;
    private bool _disposed;
    private float _currentLevel;
    private uint _activeSampleRate;
    private string? _lastError;

    private nint _waveInHandle;
    private AutoResetEvent? _dataEvent;
    private ManualResetEvent? _stopEvent;
    private bool _dataEventRefAdded;
    private Thread? _workerThread;
    private byte[][]? _pcmBuffers;
    private GCHandle[]? _pcmHandles;
    private WaveHdr[]? _headers;
    private GCHandle _headersHandle;
    private int _preparedCount;

    /// <summary>Latest normalized perceptual RMS level in [0.0, 1.0].</summary>
    public float CurrentLevel => Volatile.Read(ref _currentLevel);

    /// <summary>Sample rate in Hz of the active <c>waveIn</c> capture stream, or 0 when stopped.</summary>
    public uint ActiveSampleRate => Volatile.Read(ref _activeSampleRate);

    /// <summary>Latest non-fatal microphone capture error (e.g. permission denied or no device), or null when healthy.</summary>
    public string? LastError => Volatile.Read(ref _lastError);

    /// <summary>Whether the native <c>waveIn</c> capture loop is currently active.</summary>
    public bool IsRunning
    {
        get
        {
            lock (_sync)
            {
                return _waveInHandle != nint.Zero;
            }
        }
    }

    /// <summary>Increments the reference count and starts capture on the 0 -&gt; 1 transition.</summary>
    public void Acquire()
    {
        try
        {
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                _refCount++;
                if (_refCount == 1)
                {
                    StartLocked();
                }
            }
        }
        catch
        {
            // Never propagate native/COM audio monitor failures to UI callers.
        }
    }

    /// <summary>Decrements the reference count and stops capture on the 1 -&gt; 0 transition.</summary>
    public void Release()
    {
        try
        {
            lock (_sync)
            {
                if (_refCount <= 0)
                {
                    return;
                }

                _refCount--;
                if (_refCount == 0)
                {
                    StopLocked();
                }
            }
        }
        catch
        {
            // Never propagate teardown failures to UI callers.
        }
    }

    /// <summary>Stops capture and releases all pinned buffers and native handles.</summary>
    public void Dispose()
    {
        try
        {
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                _disposed = true;
                _refCount = 0;
                StopLocked();
            }
        }
        catch
        {
            // Never throw during Dispose.
        }
    }

    private void StartLocked()
    {
        if (_waveInHandle != nint.Zero)
        {
            return;
        }

        try
        {
            _dataEvent = new AutoResetEvent(initialState: false);
            _stopEvent = new ManualResetEvent(initialState: false);
            _dataEvent.SafeWaitHandle.DangerousAddRef(ref _dataEventRefAdded);
            nint eventHandle = _dataEvent.SafeWaitHandle.DangerousGetHandle();

            ushort blockAlign = (ushort)(Channels * (BitsPerSample / 8));
            nint handle = nint.Zero;
            uint selectedSampleRate = PreferredSampleRate;
            int openResult = TryOpenWaveIn(PreferredSampleRate, blockAlign, eventHandle, out handle);
            if (openResult != MmSysErrNoError || handle == nint.Zero)
            {
                selectedSampleRate = FallbackSampleRate;
                openResult = TryOpenWaveIn(FallbackSampleRate, blockAlign, eventHandle, out handle);
                if (openResult != MmSysErrNoError || handle == nint.Zero)
                {
                    Volatile.Write(
                        ref _lastError,
                        FormatWaveInError(openResult));
                    StopLocked();
                    return;
                }
            }

            Volatile.Write(ref _lastError, null);
            _waveInHandle = handle;
            Volatile.Write(ref _activeSampleRate, selectedSampleRate);

            int samplesPerBuffer = (int)((selectedSampleRate * BufferDurationMs) / 1000);
            int bufferByteLength = samplesPerBuffer * blockAlign;

            var pcmBuffers = new byte[BufferCount][];
            var pcmHandles = new GCHandle[BufferCount];
            var headers = new WaveHdr[BufferCount];
            _pcmBuffers = pcmBuffers;
            _pcmHandles = pcmHandles;
            _headers = headers;
            _headersHandle = GCHandle.Alloc(headers, GCHandleType.Pinned);

            uint headerSize = (uint)Marshal.SizeOf<WaveHdr>();
            for (int i = 0; i < BufferCount; i++)
            {
                pcmBuffers[i] = new byte[bufferByteLength];
                pcmHandles[i] = GCHandle.Alloc(pcmBuffers[i], GCHandleType.Pinned);
                headers[i] = new WaveHdr
                {
                    lpData = pcmHandles[i].AddrOfPinnedObject(),
                    dwBufferLength = (uint)bufferByteLength,
                    dwBytesRecorded = 0,
                    dwUser = nint.Zero,
                    dwFlags = 0,
                    dwLoops = 0,
                    lpNext = nint.Zero,
                    reserved = nint.Zero,
                };

                nint headerPtr = Marshal.UnsafeAddrOfPinnedArrayElement(headers, i);
                int prepResult = waveInPrepareHeader(_waveInHandle, headerPtr, headerSize);
                if (prepResult != MmSysErrNoError)
                {
                    StopLocked();
                    return;
                }

                _preparedCount++;

                int addResult = waveInAddBuffer(_waveInHandle, headerPtr, headerSize);
                if (addResult != MmSysErrNoError)
                {
                    StopLocked();
                    return;
                }
            }

            int startResult = waveInStart(_waveInHandle);
            if (startResult != MmSysErrNoError)
            {
                StopLocked();
                return;
            }

            nint capturedHandle = _waveInHandle;
            AutoResetEvent capturedDataEvent = _dataEvent;
            ManualResetEvent capturedStopEvent = _stopEvent;
            byte[][] capturedBuffers = pcmBuffers;
            WaveHdr[] capturedHeaders = headers;

            var worker = new Thread(() =>
                WorkerLoop(capturedHandle, capturedStopEvent, capturedDataEvent, capturedBuffers, capturedHeaders))
            {
                IsBackground = true,
                Name = "MumboMicLevelMonitor",
            };
            _workerThread = worker;
            worker.Start();
        }
        catch (Exception ex)
        {
            Volatile.Write(
                ref _lastError,
                ex is UnauthorizedAccessException
                    ? "Microphone permission denied. Enable microphone access in Windows Privacy & Security settings."
                    : $"Microphone preview unavailable: {ex.Message}");
            try
            {
                StopLocked();
            }
            catch
            {
                // Ignore secondary cleanup errors during failed start.
            }
        }
    }

    private static string FormatWaveInError(int mmResult) => mmResult switch
    {
        2 => "No microphone device was detected. Connect a microphone and try again.", // MMSYSERR_BADDEVICEID
        4 => "Microphone is currently in use by another application.", // MMSYSERR_ALLOCATED
        6 => "No audio capture driver is available for the selected microphone.", // MMSYSERR_NODRIVER
        7 => "Not enough memory to start microphone capture.", // MMSYSERR_NOMEM
        12 => "Microphone access is disabled. Check Windows Privacy & Security microphone settings.", // MMSYSERR_NOTENABLED
        32 => "Microphone format is not supported by the device.", // WAVERR_BADFORMAT
        _ => $"Microphone preview unavailable (Windows audio code {mmResult}). Check microphone permissions and device settings.",
    };

    private void StopLocked()
    {
        Volatile.Write(ref _currentLevel, 0f);

        ManualResetEvent? stopEvent = _stopEvent;
        if (stopEvent is not null)
        {
            try
            {
                stopEvent.Set();
            }
            catch (ObjectDisposedException)
            {
            }
        }

        nint handle = _waveInHandle;
        if (handle != nint.Zero)
        {
            try
            {
                _ = waveInStop(handle);
                _ = waveInReset(handle);
            }
            catch
            {
            }
        }

        Thread? worker = _workerThread;
        bool workerExited = worker is null
            || !worker.IsAlive
            || ReferenceEquals(worker, Thread.CurrentThread);
        if (!workerExited && worker is not null)
        {
            try
            {
                workerExited = worker.Join(TimeSpan.FromMilliseconds(500));
            }
            catch
            {
                workerExited = !worker.IsAlive;
            }
        }

        if (!workerExited)
        {
            // Keep native handles, pinned GCHandles, and wait events alive while the worker
            // thread is still running so we never trigger a use-after-free or AV.
            return;
        }

        _workerThread = null;
        _waveInHandle = nint.Zero;
        Volatile.Write(ref _activeSampleRate, 0u);
        if (handle != nint.Zero)
        {
            if (_headersHandle.IsAllocated && _headers is not null)
            {
                uint headerSize = (uint)Marshal.SizeOf<WaveHdr>();
                for (int i = 0; i < _preparedCount; i++)
                {
                    try
                    {
                        nint headerPtr = Marshal.UnsafeAddrOfPinnedArrayElement(_headers, i);
                        _ = waveInUnprepareHeader(handle, headerPtr, headerSize);
                    }
                    catch
                    {
                    }
                }
            }

            try
            {
                _ = waveInClose(handle);
            }
            catch
            {
            }
        }

        _preparedCount = 0;

        if (_headersHandle.IsAllocated)
        {
            try
            {
                _headersHandle.Free();
            }
            catch
            {
            }
        }

        _headers = null;

        if (_pcmHandles is not null)
        {
            for (int i = 0; i < _pcmHandles.Length; i++)
            {
                if (_pcmHandles[i].IsAllocated)
                {
                    try
                    {
                        _pcmHandles[i].Free();
                    }
                    catch
                    {
                    }
                }
            }

            _pcmHandles = null;
        }

        _pcmBuffers = null;

        if (_dataEvent is not null)
        {
            if (_dataEventRefAdded)
            {
                _dataEventRefAdded = false;
                try
                {
                    _dataEvent.SafeWaitHandle.DangerousRelease();
                }
                catch
                {
                }
            }

            try
            {
                _dataEvent.Dispose();
            }
            catch
            {
            }

            _dataEvent = null;
        }

        if (_stopEvent is not null)
        {
            try
            {
                _stopEvent.Dispose();
            }
            catch
            {
            }

            _stopEvent = null;
        }
    }

    private void WorkerLoop(
        nint handle,
        ManualResetEvent stopEvent,
        AutoResetEvent dataEvent,
        byte[][] pcmBuffers,
        WaveHdr[] headers)
    {
        uint headerSize = (uint)Marshal.SizeOf<WaveHdr>();
        WaitHandle[] waitHandles = [stopEvent, dataEvent];

        try
        {
            while (true)
            {
                int signaled = WaitHandle.WaitAny(waitHandles);
                if (signaled == 0)
                {
                    break;
                }

                for (int i = 0; i < headers.Length; i++)
                {
                    if (stopEvent.WaitOne(0))
                    {
                        return;
                    }

                    if ((Volatile.Read(ref headers[i].dwFlags) & WhdrDone) == 0)
                    {
                        continue;
                    }

                    uint bytesRecorded = Volatile.Read(ref headers[i].dwBytesRecorded);
                    float level = ComputePerceptualLevelPcm16(pcmBuffers[i], bytesRecorded);
                    Volatile.Write(ref _currentLevel, level);

                    nint headerPtr = Marshal.UnsafeAddrOfPinnedArrayElement(headers, i);
                    headers[i].dwBytesRecorded = 0;
                    int addResult = waveInAddBuffer(handle, headerPtr, headerSize);
                    if (addResult != MmSysErrNoError)
                    {
                        Volatile.Write(ref _currentLevel, 0f);
                        return;
                    }
                }
            }
        }
        catch
        {
            Volatile.Write(ref _currentLevel, 0f);
        }
    }

    private static int TryOpenWaveIn(uint sampleRate, ushort blockAlign, nint eventHandle, out nint handle)
    {
        var format = new WaveFormatEx
        {
            wFormatTag = WaveFormatPcm,
            nChannels = Channels,
            nSamplesPerSec = sampleRate,
            nAvgBytesPerSec = sampleRate * blockAlign,
            nBlockAlign = blockAlign,
            wBitsPerSample = BitsPerSample,
            cbSize = 0,
        };

        return waveInOpen(
            out handle,
            WaveMapper,
            ref format,
            eventHandle,
            nint.Zero,
            CallbackEvent);
    }

    private static float ComputePerceptualLevelPcm16(byte[] buffer, uint bytesRecorded)
    {
        int byteCount = (int)Math.Min(bytesRecorded, (uint)buffer.Length);
        int sampleCount = byteCount / 2;
        if (sampleCount <= 0)
        {
            return 0f;
        }

        double sumSquares = 0.0;
        const double invScale = 1.0 / 32_768.0;
        for (int i = 0; i < sampleCount; i++)
        {
            short sample = (short)(buffer[i * 2] | (buffer[i * 2 + 1] << 8));
            double norm = sample * invScale;
            sumSquares += norm * norm;
        }

        double rms = Math.Sqrt(sumSquares / sampleCount);
        if (!double.IsFinite(rms) || rms <= 1e-5)
        {
            return 0f;
        }

        float db = (float)(20.0 * Math.Log10(rms));
        if (!float.IsFinite(db))
        {
            return 0f;
        }

        return Math.Clamp((db - FloorDb) / -FloorDb, 0f, 1f);
    }

    [StructLayout(LayoutKind.Sequential, Pack = 2)]
    private struct WaveFormatEx
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WaveHdr
    {
        public nint lpData;
        public uint dwBufferLength;
        public uint dwBytesRecorded;
        public nint dwUser;
        public uint dwFlags;
        public uint dwLoops;
        public nint lpNext;
        public nint reserved;
    }

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInOpen(
        out nint phwi,
        uint uDeviceID,
        ref WaveFormatEx pwfx,
        nint dwCallback,
        nint dwInstance,
        uint fdwOpen);

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInPrepareHeader(nint hwi, nint pwh, uint cbwh);

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInUnprepareHeader(nint hwi, nint pwh, uint cbwh);

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInAddBuffer(nint hwi, nint pwh, uint cbwh);

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInStart(nint hwi);

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInStop(nint hwi);

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInReset(nint hwi);

    [DllImport("winmm.dll", SetLastError = false)]
    private static extern int waveInClose(nint hwi);
}
