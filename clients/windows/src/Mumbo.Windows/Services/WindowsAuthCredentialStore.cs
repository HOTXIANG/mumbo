using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Services;

/// <summary>
/// Production <see cref="IAuthCredentialStore"/> storing encrypted per-server account sessions
/// and passphrases using Win32 DPAPI <c>CurrentUser</c> (<c>CRYPTPROTECT_UI_FORBIDDEN</c>)
/// under <c>%LOCALAPPDATA%\Mumbo\auth-vault\</c>.
/// Zero tokens or passphrases are ever written in plaintext JSON, logs, or MCP snapshots.
/// Transient DPAPI key-state locks surface as <see cref="AuthCredentialStoreException"/> with
/// <see cref="AuthCredentialStoreException.IsTransientLock"/> set so callers never downgrade
/// identity silently to Guest.
/// </summary>
public sealed class WindowsAuthCredentialStore : IAuthCredentialStore
{
    private const uint CryptProtectUiForbidden = 0x1;
    private const int ErrorNotReady = 21;
    private const int NteBadKeyState = unchecked((int)0x8009000B);
    private const int ErrorBusy = 170;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private static readonly byte[] SessionPurposePrefix = Encoding.UTF8.GetBytes("mumbo-auth-session-v1:");
    private static readonly byte[] PassphrasePurposePrefix = Encoding.UTF8.GetBytes("mumbo-server-passphrase-v1:");
    private static readonly byte[] AccountPasswordPurposePrefix = Encoding.UTF8.GetBytes("mumbo-account-password-v1:");

    private readonly string _vaultDirectory;
    private readonly object _sync = new();

    public WindowsAuthCredentialStore(string? vaultDirectory = null)
    {
        _vaultDirectory = vaultDirectory ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "auth-vault");
    }

    public StoredAuthSession? LoadAuthSession(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string path = BuildEntryPath(canonical, "session");
        byte[]? plain = ReadProtectedBytes(path, BuildEntropy(SessionPurposePrefix, canonical));
        if (plain is null)
        {
            return null;
        }

        try
        {
            return JsonSerializer.Deserialize<StoredAuthSession>(plain, JsonOptions);
        }
        catch (JsonException)
        {
            return null;
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    public void SaveAuthSession(StoredAuthSession session)
    {
        ArgumentNullException.ThrowIfNull(session);
        string canonical = ServerUrlNormalizer.CredentialScopeKey(session.CanonicalServerUrl);
        StoredAuthSession normalized = session with { CanonicalServerUrl = canonical };
        string path = BuildEntryPath(canonical, "session");
        byte[] plain = JsonSerializer.SerializeToUtf8Bytes(normalized, JsonOptions);
        try
        {
            WriteProtectedBytes(path, plain, BuildEntropy(SessionPurposePrefix, canonical));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    public void DeleteAuthSession(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        DeleteEntry(BuildEntryPath(canonical, "session"));
    }

    public string? LoadServerPassphrase(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string path = BuildEntryPath(canonical, "passphrase");
        byte[]? plain = ReadProtectedBytes(path, BuildEntropy(PassphrasePurposePrefix, canonical));
        if (plain is null)
        {
            return null;
        }

        try
        {
            return Encoding.UTF8.GetString(plain);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    public void SaveServerPassphrase(string serverUrl, string passphrase)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string path = BuildEntryPath(canonical, "passphrase");
        byte[] plain = Encoding.UTF8.GetBytes(passphrase ?? string.Empty);
        try
        {
            WriteProtectedBytes(path, plain, BuildEntropy(PassphrasePurposePrefix, canonical));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    public void DeleteServerPassphrase(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        DeleteEntry(BuildEntryPath(canonical, "passphrase"));
    }

    public string? LoadAccountPassword(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string path = BuildEntryPath(canonical, "password");
        byte[]? plain = ReadProtectedBytes(path, BuildEntropy(AccountPasswordPurposePrefix, canonical));
        if (plain is null)
        {
            return null;
        }

        try
        {
            try
            {
                StoredAccountPassword? record = JsonSerializer.Deserialize<StoredAccountPassword>(plain, JsonOptions);
                if (record is not null)
                {
                    return record.Password;
                }
            }
            catch (JsonException)
            {
                // Fall back to raw UTF-8 only for legacy low-level callers; LoadAccountPasswordRecord fails closed.
            }

            return Encoding.UTF8.GetString(plain);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    public void SaveAccountPassword(string serverUrl, string password)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        SaveAccountPasswordEnvelope(new StoredAccountPassword(canonical, string.Empty, password ?? string.Empty));
    }

    public void DeleteAccountPassword(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        DeleteEntry(BuildEntryPath(canonical, "password"));
    }

    public bool HasAccountPassword(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string path = BuildEntryPath(canonical, "password");
        lock (_sync)
        {
            return File.Exists(path);
        }
    }

    public StoredAccountPassword? LoadAccountPasswordRecord(string serverUrl)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string path = BuildEntryPath(canonical, "password");
        byte[]? plain = ReadProtectedBytes(path, BuildEntropy(AccountPasswordPurposePrefix, canonical));
        if (plain is null)
        {
            return null;
        }

        try
        {
            StoredAccountPassword? record = JsonSerializer.Deserialize<StoredAccountPassword>(plain, JsonOptions);
            if (record is null)
            {
                return null;
            }

            if (!ServerUrlNormalizer.TryCredentialScopeKey(record.CanonicalServerUrl, out string recordCanonical)
                || !string.Equals(recordCanonical, canonical, StringComparison.Ordinal))
            {
                return null;
            }

            return record with
            {
                CanonicalServerUrl = canonical,
                NormalizedUsername = AccountAuthValidation.NormalizeUsername(record.NormalizedUsername),
            };
        }
        catch (JsonException)
        {
            // Missing or corrupted owner metadata strictly fails closed.
            return null;
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    public void SaveAccountPasswordRecord(string serverUrl, string normalizedUsername, string password)
    {
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string owner = AccountAuthValidation.NormalizeUsername(normalizedUsername);
        if (owner.Length == 0)
        {
            throw new ArgumentException("Owner username is required when saving an account password.", nameof(normalizedUsername));
        }

        SaveAccountPasswordEnvelope(new StoredAccountPassword(canonical, owner, password ?? string.Empty));
    }

    private void SaveAccountPasswordEnvelope(StoredAccountPassword record)
    {
        string path = BuildEntryPath(record.CanonicalServerUrl, "password");
        byte[] plain = JsonSerializer.SerializeToUtf8Bytes(record, JsonOptions);
        try
        {
            WriteProtectedBytes(path, plain, BuildEntropy(AccountPasswordPurposePrefix, record.CanonicalServerUrl));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    private string BuildEntryPath(string canonicalServerUrl, string kind)
    {
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(canonicalServerUrl));
        string key = Convert.ToHexString(hash).ToLowerInvariant();
        return Path.Combine(_vaultDirectory, $"{kind}-{key}.bin");
    }

    private static byte[] BuildEntropy(byte[] prefix, string canonicalServerUrl)
    {
        byte[] urlBytes = Encoding.UTF8.GetBytes(canonicalServerUrl);
        byte[] combined = new byte[prefix.Length + urlBytes.Length];
        Buffer.BlockCopy(prefix, 0, combined, 0, prefix.Length);
        Buffer.BlockCopy(urlBytes, 0, combined, prefix.Length, urlBytes.Length);
        try
        {
            return SHA256.HashData(combined);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(combined);
            CryptographicOperations.ZeroMemory(urlBytes);
        }
    }

    private byte[]? ReadProtectedBytes(string path, byte[] entropy)
    {
        lock (_sync)
        {
            if (!File.Exists(path))
            {
                return null;
            }

            byte[] encrypted;
            try
            {
                encrypted = File.ReadAllBytes(path);
            }
            catch (IOException ex) when (IsTransientIoError(ex))
            {
                throw new AuthCredentialStoreException(
                    "Secure credential storage is temporarily locked.",
                    isTransientLock: true,
                    innerException: ex);
            }
            catch (UnauthorizedAccessException ex)
            {
                throw new AuthCredentialStoreException(
                    "Secure credential storage is temporarily inaccessible.",
                    isTransientLock: true,
                    innerException: ex);
            }

            if (encrypted.Length == 0)
            {
                return null;
            }

            return DpapiUnprotect(encrypted, entropy);
        }
    }

    private void WriteProtectedBytes(string path, byte[] plain, byte[] entropy)
    {
        lock (_sync)
        {
            Directory.CreateDirectory(_vaultDirectory);
            byte[] encrypted = DpapiProtect(plain, entropy);
            string tempPath = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                using (var fs = new FileStream(
                    tempPath,
                    FileMode.CreateNew,
                    FileAccess.Write,
                    FileShare.None,
                    bufferSize: 4096,
                    options: FileOptions.WriteThrough))
                {
                    fs.Write(encrypted, 0, encrypted.Length);
                }

                File.Move(tempPath, path, overwrite: true);
            }
            catch (IOException ex) when (IsTransientIoError(ex))
            {
                TryDeleteFile(tempPath);
                throw new AuthCredentialStoreException(
                    "Secure credential storage is temporarily locked.",
                    isTransientLock: true,
                    innerException: ex);
            }
            catch (UnauthorizedAccessException ex)
            {
                TryDeleteFile(tempPath);
                throw new AuthCredentialStoreException(
                    "Secure credential storage is temporarily inaccessible.",
                    isTransientLock: true,
                    innerException: ex);
            }
            catch
            {
                TryDeleteFile(tempPath);
                throw;
            }
        }
    }

    private void DeleteEntry(string path)
    {
        lock (_sync)
        {
            if (!File.Exists(path))
            {
                return;
            }

            try
            {
                File.Delete(path);
            }
            catch (IOException ex) when (IsTransientIoError(ex))
            {
                throw new AuthCredentialStoreException(
                    "Secure credential storage is temporarily locked.",
                    isTransientLock: true,
                    innerException: ex);
            }
            catch (UnauthorizedAccessException ex)
            {
                throw new AuthCredentialStoreException(
                    "Secure credential storage is temporarily inaccessible.",
                    isTransientLock: true,
                    innerException: ex);
            }
        }
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
            // Best-effort cleanup of temp file.
        }
    }

    private static bool IsTransientIoError(IOException ex)
    {
        int code = ex.HResult & 0xFFFF;
        return code is ErrorNotReady or ErrorBusy;
    }

    private static bool IsTransientDpapiError(int win32Error) =>
        win32Error == ErrorNotReady || win32Error == NteBadKeyState || win32Error == ErrorBusy;

    private static byte[] DpapiProtect(byte[] plain, byte[] entropy)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new AuthCredentialStoreException(
                "Windows DPAPI credential storage is only available on Windows.",
                isTransientLock: true);
        }

        DataBlob inputBlob = default;
        DataBlob entropyBlob = default;
        DataBlob outputBlob = default;
        try
        {
            inputBlob = CreateBlob(plain);
            entropyBlob = CreateBlob(entropy);
            if (!CryptProtectData(
                ref inputBlob,
                szDataDescr: "MumboAuthCredential",
                ref entropyBlob,
                pvReserved: nint.Zero,
                pPromptStruct: nint.Zero,
                dwFlags: CryptProtectUiForbidden,
                ref outputBlob))
            {
                int err = Marshal.GetLastWin32Error();
                throw new AuthCredentialStoreException(
                    $"Failed to protect credential (0x{err:X8}).",
                    isTransientLock: IsTransientDpapiError(err));
            }

            return CopyAndFreeBlob(ref outputBlob);
        }
        finally
        {
            FreeInputBlob(ref inputBlob);
            FreeInputBlob(ref entropyBlob);
        }
    }

    private static byte[] DpapiUnprotect(byte[] encrypted, byte[] entropy)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new AuthCredentialStoreException(
                "Windows DPAPI credential storage is only available on Windows.",
                isTransientLock: true);
        }

        DataBlob inputBlob = default;
        DataBlob entropyBlob = default;
        DataBlob outputBlob = default;
        try
        {
            inputBlob = CreateBlob(encrypted);
            entropyBlob = CreateBlob(entropy);
            if (!CryptUnprotectData(
                ref inputBlob,
                ppszDataDescr: nint.Zero,
                ref entropyBlob,
                pvReserved: nint.Zero,
                pPromptStruct: nint.Zero,
                dwFlags: CryptProtectUiForbidden,
                ref outputBlob))
            {
                int err = Marshal.GetLastWin32Error();
                throw new AuthCredentialStoreException(
                    $"Failed to unprotect credential (0x{err:X8}).",
                    isTransientLock: IsTransientDpapiError(err));
            }

            return CopyAndFreeBlob(ref outputBlob);
        }
        finally
        {
            FreeInputBlob(ref inputBlob);
            FreeInputBlob(ref entropyBlob);
        }
    }

    private static DataBlob CreateBlob(byte[] data)
    {
        nint ptr = Marshal.AllocHGlobal(data.Length);
        Marshal.Copy(data, 0, ptr, data.Length);
        return new DataBlob { cbData = data.Length, pbData = ptr };
    }

    private static void FreeInputBlob(ref DataBlob blob)
    {
        if (blob.pbData == nint.Zero)
        {
            return;
        }

        unsafe
        {
            var span = new Span<byte>((void*)blob.pbData, blob.cbData);
            CryptographicOperations.ZeroMemory(span);
        }

        Marshal.FreeHGlobal(blob.pbData);
        blob = default;
    }

    private static byte[] CopyAndFreeBlob(ref DataBlob blob)
    {
        try
        {
            var result = new byte[blob.cbData];
            Marshal.Copy(blob.pbData, result, 0, blob.cbData);
            return result;
        }
        finally
        {
            if (blob.pbData != nint.Zero)
            {
                unsafe
                {
                    var span = new Span<byte>((void*)blob.pbData, blob.cbData);
                    CryptographicOperations.ZeroMemory(span);
                }

                LocalFree(blob.pbData);
                blob = default;
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob
    {
        public int cbData;
        public nint pbData;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(
        ref DataBlob pDataIn,
        string? szDataDescr,
        ref DataBlob pOptionalEntropy,
        nint pvReserved,
        nint pPromptStruct,
        uint dwFlags,
        ref DataBlob pDataOut);

    [DllImport("crypt32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(
        ref DataBlob pDataIn,
        nint ppszDataDescr,
        ref DataBlob pOptionalEntropy,
        nint pvReserved,
        nint pPromptStruct,
        uint dwFlags,
        ref DataBlob pDataOut);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern nint LocalFree(nint hMem);
}
