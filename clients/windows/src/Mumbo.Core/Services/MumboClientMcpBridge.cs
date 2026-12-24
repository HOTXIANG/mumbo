using Mumbo.Core.Interop;

namespace Mumbo.Core.Services;

/// <summary>
/// Managed wrapper around the shared Rust <c>mumbo_core_mcp_*</c> C-ABI debug bridge
/// for Windows WinUI 3 developer builds and offline AI-agent testing.
/// </summary>
public sealed class MumboClientMcpBridge : IDisposable
{
    private nint _handle;
    private bool _disposed;

    public MumboClientMcpBridge(string platform = "windows")
    {
        _handle = MumboCoreNative.CreateMcpHandle(platform);
        if (_handle == nint.Zero)
        {
            throw new InvalidOperationException("Failed to initialize mumbo-core MCP debug bridge handle.");
        }
    }

    /// <summary>
    /// Dispatches a JSON-RPC 2.0 MCP message against the native Rust bridge.
    /// Returns <see langword="null"/> for notifications that require no response.
    /// </summary>
    public string? HandleJson(string requestJson)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        return MumboCoreNative.HandleMcpJson(_handle, requestJson);
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        if (_handle != nint.Zero)
        {
            MumboCoreNative.DestroyMcpHandle(_handle);
            _handle = nint.Zero;
        }
    }
}
