using System.Net;
using System.Text.Json.Serialization;
using Mumbo.Core.Services;

namespace Mumbo.Core.Models;

/// <summary>Account authentication mode supported by the control plane (<c>POST /api/v1/auth/session</c>).</summary>
public enum AccountAuthMode
{
    LocalLogin = 0,
    LocalRegister = 1,
    Invite = 2,
    Passphrase = 3,
}

public static class AccountAuthModeExtensions
{
    public static string ToWireValue(this AccountAuthMode mode) => mode switch
    {
        AccountAuthMode.LocalLogin => "local_login",
        AccountAuthMode.LocalRegister => "local_register",
        AccountAuthMode.Invite => "invite",
        AccountAuthMode.Passphrase => "passphrase",
        _ => "local_login",
    };

    public static string DisplayTitle(this AccountAuthMode mode) => mode switch
    {
        AccountAuthMode.LocalLogin => "Sign In",
        AccountAuthMode.LocalRegister => "Create Account",
        AccountAuthMode.Invite => "Invite Code",
        AccountAuthMode.Passphrase => "Passphrase",
        _ => "Sign In",
    };
}

/// <summary>External identity link metadata returned inside <see cref="AuthUser"/>.</summary>
public sealed record AuthExternalIdentity(
    [property: JsonPropertyName("provider")] string Provider,
    [property: JsonPropertyName("subject")] string Subject,
    [property: JsonPropertyName("linked_at")] string LinkedAt);

/// <summary>Authenticated user profile returned by <c>/api/v1/auth/*</c>.</summary>
public sealed record AuthUser(
    [property: JsonPropertyName("user_id")] string UserId,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("provider")] string Provider,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("last_seen_at")] string LastSeenAt,
    [property: JsonPropertyName("username")] string? Username = null,
    [property: JsonPropertyName("external_identities")] IReadOnlyList<AuthExternalIdentity>? ExternalIdentities = null);

/// <summary>Request payload for <c>POST /api/v1/auth/session</c>. Secrets are redacted in <see cref="ToString"/>.</summary>
public sealed record AuthSessionRequest(
    [property: JsonPropertyName("mode"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Mode = null,
    [property: JsonPropertyName("display_name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? DisplayName = null,
    [property: JsonPropertyName("passphrase"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Passphrase = null,
    [property: JsonPropertyName("invite_code"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? InviteCode = null,
    [property: JsonPropertyName("username"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Username = null,
    [property: JsonPropertyName("password"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Password = null)
{
    public override string ToString() =>
        $"AuthSessionRequest(Mode={Mode ?? "(default)"}, Username={(Username is null ? "(none)" : Username)}, DisplayName={(DisplayName is null ? "(none)" : DisplayName)}, Password={(Password is null ? "(none)" : "[REDACTED]")}, Passphrase={(Passphrase is null ? "(none)" : "[REDACTED]")}, InviteCode={(InviteCode is null ? "(none)" : "[REDACTED]")})";
}

/// <summary>Response payload from <c>POST /api/v1/auth/session</c> and <c>POST /api/v1/auth/refresh</c>. Tokens are redacted in <see cref="ToString"/>.</summary>
public sealed record AuthSessionResponse(
    [property: JsonPropertyName("user")] AuthUser User,
    [property: JsonPropertyName("access_token")] string AccessToken,
    [property: JsonPropertyName("access_expires_at")] string AccessExpiresAt,
    [property: JsonPropertyName("refresh_token")] string RefreshToken,
    [property: JsonPropertyName("refresh_expires_at")] string RefreshExpiresAt,
    [property: JsonPropertyName("family_id")] string FamilyId,
    [property: JsonPropertyName("auth_method")] string AuthMethod)
{
    public override string ToString() =>
        $"AuthSessionResponse(UserId={User.UserId}, AuthMethod={AuthMethod}, FamilyId={FamilyId}, AccessToken=[REDACTED], RefreshToken=[REDACTED])";
}

/// <summary>Request payload for <c>POST /api/v1/auth/refresh</c>. Token is redacted in <see cref="ToString"/>.</summary>
public sealed record AuthRefreshRequest(
    [property: JsonPropertyName("refresh_token")] string RefreshToken)
{
    public override string ToString() => "AuthRefreshRequest(RefreshToken=[REDACTED])";
}

/// <summary>Request payload for <c>POST /api/v1/auth/logout</c>. Token is redacted in <see cref="ToString"/>.</summary>
public sealed record AuthLogoutRequest(
    [property: JsonPropertyName("refresh_token"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? RefreshToken = null)
{
    public override string ToString() =>
        $"AuthLogoutRequest(RefreshToken={(RefreshToken is null ? "(none)" : "[REDACTED]")})";
}

/// <summary>Response payload from <c>GET /api/v1/auth/me</c>.</summary>
public sealed record AuthMeResponse(
    [property: JsonPropertyName("user")] AuthUser User,
    [property: JsonPropertyName("family_id")] string FamilyId,
    [property: JsonPropertyName("access_expires_at")] string AccessExpiresAt,
    [property: JsonPropertyName("auth_method")] string AuthMethod);

/// <summary>Secret-free resolved identity summary safe for UI state, logs, and MCP snapshots.</summary>
public sealed record ResolvedIdentitySummary(
    string CanonicalServerUrl,
    string UserId,
    string DisplayName,
    string? Username,
    string Provider,
    string AuthMethod,
    IReadOnlyList<string> Roles,
    bool HasStoredCredentials,
    bool IsCredentialStoreLocked)
{
    public bool IsGuest =>
        string.Equals(AuthMethod, "guest", StringComparison.OrdinalIgnoreCase)
        || string.Equals(Provider, "guest", StringComparison.OrdinalIgnoreCase);

    public bool IsSignedInAccount => !IsGuest && !string.IsNullOrWhiteSpace(UserId);

    /// <summary>
    /// Human-readable display label that never leaks a raw <c>usr_...</c> account ID
    /// when a display name or username is available, falling back to <c>"Member"</c> for non-Guest accounts.
    /// </summary>
    public string PreferredDisplayLabel =>
        ResolvePreferredDisplayLabel(DisplayName, Username, UserId, IsGuest);

    /// <summary>Human-readable handle without leading <c>@</c>, or <see langword="null"/> instead of exposing <c>usr_...</c>.</summary>
    public string? PreferredHandle =>
        ResolvePreferredHandle(Username, UserId);

    public string IdentityTypeLabel => IsGuest ? "Guest" : "Registered";

    public static bool IsAccountUserId(string? value) =>
        !string.IsNullOrWhiteSpace(value)
        && value.Trim().StartsWith("usr_", StringComparison.Ordinal);

    /// <summary>
    /// Resolves a human-readable display label with precedence:
    /// trimmed non-<c>usr_</c> <paramref name="displayName"/> → trimmed <paramref name="username"/>
    /// → <paramref name="userId"/> (Guests only, or <c>"Guest"</c>) → <c>"Member"</c>.
    /// </summary>
    public static string ResolvePreferredDisplayLabel(
        string? displayName,
        string? username,
        string? userId,
        bool isGuest)
    {
        string trimmedDisplay = (displayName ?? string.Empty).Trim();
        if (trimmedDisplay.Length > 0 && !IsAccountUserId(trimmedDisplay))
        {
            return trimmedDisplay;
        }

        string? cleanUsername = NormalizeHandleComponent(username);
        if (cleanUsername is not null)
        {
            return cleanUsername;
        }

        string trimmedId = (userId ?? string.Empty).Trim();
        if (isGuest)
        {
            return trimmedId.Length == 0 ? "Guest" : trimmedId;
        }

        return "Member";
    }

    /// <summary>Resolves a human-readable handle (without leading <c>@</c>), returning <see langword="null"/> for <c>usr_...</c>.</summary>
    public static string? ResolvePreferredHandle(string? username, string? userId)
    {
        string? cleanUsername = NormalizeHandleComponent(username);
        if (cleanUsername is not null)
        {
            return cleanUsername;
        }

        string trimmedId = (userId ?? string.Empty).Trim();
        if (trimmedId.Length == 0 || IsAccountUserId(trimmedId))
        {
            return null;
        }

        return trimmedId;
    }

    private static string? NormalizeHandleComponent(string? raw)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            return null;
        }

        if (trimmed.StartsWith('@'))
        {
            trimmed = trimmed[1..].Trim();
        }

        if (trimmed.Length == 0 || IsAccountUserId(trimmed))
        {
            return null;
        }

        return trimmed;
    }

    public ResolvedIdentitySummary WithCredentialStoreLocked(bool locked) =>
        this with { IsCredentialStoreLocked = locked };

    public static ResolvedIdentitySummary GuestFallback(
        string canonicalServerUrl,
        string identity,
        string displayName) =>
        new(
            CanonicalServerUrl: canonicalServerUrl,
            UserId: identity,
            DisplayName: string.IsNullOrWhiteSpace(displayName) ? identity : displayName,
            Username: null,
            Provider: "guest",
            AuthMethod: "guest",
            Roles: [],
            HasStoredCredentials: false,
            IsCredentialStoreLocked: false);
}

/// <summary>
/// Remembered account password record bound strictly to <c>(CanonicalServerUrl, NormalizedUsername)</c>
/// so a single vault slot per canonical server URL can never leak across accounts.
/// Never logged or serialized outside <see cref="IAuthCredentialStore"/>.
/// </summary>
public sealed record StoredAccountPassword(
    string CanonicalServerUrl,
    string NormalizedUsername,
    string Password)
{
    public override string ToString() =>
        $"StoredAccountPassword(Server={CanonicalServerUrl}, HasOwner={!string.IsNullOrEmpty(NormalizedUsername)}, Password=[REDACTED])";
}

/// <summary>
/// Full authenticated session persisted solely inside <see cref="IAuthCredentialStore"/>
/// (DPAPI <c>CurrentUser</c> in production, in-memory store in tests).
/// Never logged, written to plaintext JSON, or serialized into MCP snapshots.
/// </summary>
public sealed record StoredAuthSession(
    string CanonicalServerUrl,
    AuthUser User,
    string RefreshToken,
    string RefreshExpiresAt,
    string? AccessToken,
    string? AccessExpiresAt,
    string FamilyId,
    string AuthMethod,
    IReadOnlyList<string> Roles)
{
    public bool IsGuest =>
        string.Equals(AuthMethod, "guest", StringComparison.OrdinalIgnoreCase)
        || string.Equals(User.Provider, "guest", StringComparison.OrdinalIgnoreCase);

    public ResolvedIdentitySummary ToRedactedSummary(
        bool hasStoredCredentials,
        bool isCredentialStoreLocked) =>
        new(
            CanonicalServerUrl: CanonicalServerUrl,
            UserId: User.UserId,
            DisplayName: string.IsNullOrWhiteSpace(User.DisplayName) ? User.UserId : User.DisplayName,
            Username: User.Username,
            Provider: User.Provider,
            AuthMethod: AuthMethod,
            Roles: Roles,
            HasStoredCredentials: hasStoredCredentials,
            IsCredentialStoreLocked: isCredentialStoreLocked);

    public static StoredAuthSession FromResponse(
        string serverUrl,
        AuthSessionResponse response,
        IReadOnlyList<string>? roles = null)
    {
        ArgumentNullException.ThrowIfNull(response);
        string canonical = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        return new StoredAuthSession(
            CanonicalServerUrl: canonical,
            User: response.User,
            RefreshToken: response.RefreshToken,
            RefreshExpiresAt: response.RefreshExpiresAt,
            AccessToken: response.AccessToken,
            AccessExpiresAt: response.AccessExpiresAt,
            FamilyId: response.FamilyId,
            AuthMethod: response.AuthMethod,
            Roles: roles?.ToArray() ?? []);
    }

    public override string ToString() =>
        $"StoredAuthSession(Server={CanonicalServerUrl}, UserId={User.UserId}, AuthMethod={AuthMethod}, AccessToken=[REDACTED], RefreshToken=[REDACTED])";
}

/// <summary>Canonical URL normalizer scoping stored credentials strictly per control-plane origin and path.</summary>
public static class ServerUrlNormalizer
{
    public static string CredentialScopeKey(string rawUrl)
    {
        string trimmed = (rawUrl ?? string.Empty).Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? uri)
            || (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps))
        {
            throw new ArgumentException("Server URL must be a valid http:// or https:// URI.", nameof(rawUrl));
        }

        string scheme = uri.Scheme.ToLowerInvariant();
        string host = uri.Host.ToLowerInvariant();
        bool isDefaultPort = uri.IsDefaultPort
            || (scheme == "http" && uri.Port == 80)
            || (scheme == "https" && uri.Port == 443);
        string portPart = isDefaultPort ? string.Empty : $":{uri.Port}";
        string hostPart = host.Contains(':', StringComparison.Ordinal) && !host.StartsWith('[')
            ? $"[{host}]"
            : host;

        string path = uri.AbsolutePath.TrimEnd('/');
        return $"{scheme}://{hostPart}{portPart}{path}";
    }

    public static bool TryCredentialScopeKey(string? rawUrl, out string canonical)
    {
        canonical = string.Empty;
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return false;
        }

        try
        {
            canonical = CredentialScopeKey(rawUrl);
            return true;
        }
        catch (ArgumentException)
        {
            return false;
        }
    }
}

/// <summary>Exception thrown by <see cref="IAuthCredentialStore"/> implementations.</summary>
public sealed class AuthCredentialStoreException : Exception
{
    public AuthCredentialStoreException(string message, bool isTransientLock = false, Exception? innerException = null)
        : base(message, innerException)
    {
        IsTransientLock = isTransientLock;
    }

    /// <summary>
    /// When <see langword="true"/>, the secure vault is temporarily locked/unavailable and
    /// callers must NOT silently downgrade the user's identity to Guest.
    /// </summary>
    public bool IsTransientLock { get; }
}

/// <summary>
/// Platform secure storage boundary for account session tokens, server passphrases,
/// and opt-in remembered account passwords bound to canonical server URL and owner username.
/// Production uses DPAPI <c>CurrentUser</c>; unit tests use <see cref="InMemoryAuthCredentialStore"/>.
/// </summary>
public interface IAuthCredentialStore
{
    StoredAuthSession? LoadAuthSession(string serverUrl);

    void SaveAuthSession(StoredAuthSession session);

    void DeleteAuthSession(string serverUrl);

    string? LoadServerPassphrase(string serverUrl);

    void SaveServerPassphrase(string serverUrl, string passphrase);

    void DeleteServerPassphrase(string serverUrl);

    string? LoadAccountPassword(string serverUrl);

    void SaveAccountPassword(string serverUrl, string password);

    void DeleteAccountPassword(string serverUrl);

    /// <summary>Returns <see langword="true"/> when a remembered password entry exists without decrypting/exposing secret bytes.</summary>
    bool HasAccountPassword(string serverUrl) => !string.IsNullOrEmpty(LoadAccountPassword(serverUrl));

    /// <summary>
    /// Loads the owner-bound remembered password record for <paramref name="serverUrl"/>.
    /// Defaults to <see langword="null"/> (fail-closed) if a store implementation does not support owner metadata.
    /// </summary>
    StoredAccountPassword? LoadAccountPasswordRecord(string serverUrl) => null;

    /// <summary>
    /// Saves a remembered account password strictly bound to <paramref name="normalizedUsername"/>.
    /// Stores must reject empty usernames when enforcing owner binding.
    /// </summary>
    void SaveAccountPasswordRecord(string serverUrl, string normalizedUsername, string password)
    {
        if (string.IsNullOrWhiteSpace(normalizedUsername))
        {
            throw new ArgumentException("Owner username is required when saving an account password.", nameof(normalizedUsername));
        }

        SaveAccountPassword(serverUrl, password);
    }
}

/// <summary>Thread-safe in-memory credential store for offline tests with simulated lock support.</summary>
public sealed class InMemoryAuthCredentialStore : IAuthCredentialStore
{
    private readonly object _sync = new();
    private readonly Dictionary<string, StoredAuthSession> _sessions = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _passphrases = new(StringComparer.Ordinal);
    private readonly Dictionary<string, StoredAccountPassword> _accountPasswords = new(StringComparer.Ordinal);
    private bool _isLocked;

    public bool IsLocked
    {
        get
        {
            lock (_sync)
            {
                return _isLocked;
            }
        }
        set
        {
            lock (_sync)
            {
                _isLocked = value;
            }
        }
    }

    public StoredAuthSession? LoadAuthSession(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            return _sessions.GetValueOrDefault(key);
        }
    }

    public void SaveAuthSession(StoredAuthSession session)
    {
        ArgumentNullException.ThrowIfNull(session);
        string key = ServerUrlNormalizer.CredentialScopeKey(session.CanonicalServerUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            _sessions[key] = session with { CanonicalServerUrl = key };
        }
    }

    public void DeleteAuthSession(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            _sessions.Remove(key);
        }
    }

    public string? LoadServerPassphrase(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            return _passphrases.GetValueOrDefault(key);
        }
    }

    public void SaveServerPassphrase(string serverUrl, string passphrase)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            _passphrases[key] = passphrase;
        }
    }

    public void DeleteServerPassphrase(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            _passphrases.Remove(key);
        }
    }

    public string? LoadAccountPassword(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            return _accountPasswords.TryGetValue(key, out StoredAccountPassword? record)
                ? record.Password
                : null;
        }
    }

    public void SaveAccountPassword(string serverUrl, string password)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            _accountPasswords[key] = new StoredAccountPassword(key, string.Empty, password);
        }
    }

    public void DeleteAccountPassword(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            _accountPasswords.Remove(key);
        }
    }

    public bool HasAccountPassword(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            return _accountPasswords.ContainsKey(key);
        }
    }

    public StoredAccountPassword? LoadAccountPasswordRecord(string serverUrl)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        lock (_sync)
        {
            ThrowIfLocked();
            return _accountPasswords.GetValueOrDefault(key);
        }
    }

    public void SaveAccountPasswordRecord(string serverUrl, string normalizedUsername, string password)
    {
        string key = ServerUrlNormalizer.CredentialScopeKey(serverUrl);
        string owner = AccountAuthValidation.NormalizeUsername(normalizedUsername);
        if (owner.Length == 0)
        {
            throw new ArgumentException("Owner username is required when saving an account password.", nameof(normalizedUsername));
        }

        lock (_sync)
        {
            ThrowIfLocked();
            _accountPasswords[key] = new StoredAccountPassword(key, owner, password);
        }
    }

    private void ThrowIfLocked()
    {
        if (_isLocked)
        {
            throw new AuthCredentialStoreException(
                "Secure credential storage is currently locked.",
                isTransientLock: true);
        }
    }
}

public enum IdentityResolutionKind
{
    None = 0,
    Resolved = 1,
    DeferredVaultLocked = 2,
    PreservedCachedIdentity = 3,
    Failed = 4,
}

public sealed record IdentityResolutionOutcome(
    IdentityResolutionKind Kind,
    StoredAuthSession? Session = null,
    ResolvedIdentitySummary? Summary = null,
    string? ErrorMessage = null);

/// <summary>
/// Client-side input validation matching <c>server/internal/auth/service.go</c>
/// and Apple <c>MumboAccountAuthValidation</c>.
/// </summary>
public static class AccountAuthValidation
{
    public const int MinUsernameLength = 3;
    public const int MaxUsernameLength = 64;
    public const int MinPasswordLength = 8;
    public const int MaxPasswordLength = 128;

    public static string NormalizeUsername(string? raw) =>
        (raw ?? string.Empty).Trim().ToLowerInvariant();

    public static string? ValidateUsername(string? raw)
    {
        string normalized = NormalizeUsername(raw);
        if (normalized.Length < MinUsernameLength)
        {
            return "Username must be at least 3 characters.";
        }

        if (normalized.Length > MaxUsernameLength)
        {
            return "Username must be 64 characters or fewer.";
        }

        foreach (char c in normalized)
        {
            bool isLowerAlpha = c is >= 'a' and <= 'z';
            bool isDigit = c is >= '0' and <= '9';
            bool isAllowedPunct = c is '_' or '-' or '.';
            if (!isLowerAlpha && !isDigit && !isAllowedPunct)
            {
                return "Username may only contain letters, numbers, '_', '-', and '.'.";
            }
        }

        return null;
    }

    public static string? ValidateRegistrationPassword(string? raw)
    {
        string value = raw ?? string.Empty;
        if (value.Length < MinPasswordLength)
        {
            return "Password must be at least 8 characters.";
        }

        if (value.Length > MaxPasswordLength)
        {
            return "Password must be 128 characters or fewer.";
        }

        return null;
    }
}

/// <summary>
/// Static, privacy-safe copy and error predicates for Account Auth, Guest DM rejection,
/// and Operator Token capability gating. Never echoes secrets, peer IDs, or message bodies.
/// </summary>
public static class AccountAuthCopy
{
    public const string DirectMessagesRequireAccount = "Direct messages require a signed-in account.";
    public const string DirectMessageFailureReasonSignInRequired = "Sign in required";
    public const string OperatorTokenExplanation =
        "An Operator Token (MUMBO_ADMIN_BOOTSTRAP_TOKEN) is for server administration and is separate from a normal user account password.";
    public const string AdminApiUnavailableTitle = "Admin API Unavailable on This Listener";
    public const string AdminApiUnavailableMessage =
        "Admin API is not mounted on the main client listener. Enable MUMBO_ADMIN_ENABLED=true and set MUMBO_ADMIN_LISTEN_ADDR=\"\" on the server to use Operator Token moderation here. Operator Tokens are separate from normal user account passwords.";
    public const string AdminApiNotFoundMessage =
        "Admin API endpoint was not found (HTTP 404). It may be disabled or bound to a dedicated loopback listener (MUMBO_ADMIN_LISTEN_ADDR). Enable MUMBO_ADMIN_ENABLED=true and set MUMBO_ADMIN_LISTEN_ADDR=\"\" to expose it here.";
    public const string SignedInRejoinToast = "Signed in. Rejoin the channel to refresh your channel session.";
    public const string VaultLockedToast = "Waiting for secure storage to unlock before reconnecting.";
    public const string SignedOutPendingWipeToast = "Signed out on server; local credential wipe pending unlock.";
    public const string PasswordRequiredToast = "Please enter your account password to sign in.";
    public const string SessionExpiredToast = "Your session expired. Please sign in again.";
    public const string LeaveServerLabel = "Leave Server";
    public const string DisconnectFromServerTooltip = "Disconnect from Server";

    public static bool IsDirectMessageAccountRequiredError(Exception? error) =>
        error is MumboApiException apiEx
        && apiEx.StatusCode == HttpStatusCode.Forbidden
        && string.Equals(apiEx.ErrorCode, "account_required", StringComparison.OrdinalIgnoreCase);

    public static bool IsAdminApiNotFoundError(Exception? error) =>
        error is MumboApiException apiEx
        && apiEx.StatusCode == HttpStatusCode.NotFound;
}

/// <summary>
/// Maps <c>POST /api/v1/auth/session</c> and auth errors strictly to static, secret-free messages.
/// Never echoes submitted passwords, passphrases, invite codes, or raw server internals.
/// </summary>
public static class AccountAuthErrorMapper
{
    public static string UserMessage(Exception? error)
    {
        if (error is AuthCredentialStoreException { IsTransientLock: true })
        {
            return AccountAuthCopy.VaultLockedToast;
        }

        if (error is not MumboApiException apiEx)
        {
            return "Unable to reach the server. Please check your connection and try again.";
        }

        string code = (apiEx.ErrorCode ?? string.Empty).Trim().ToLowerInvariant();
        return code switch
        {
            "invalid_credentials" => "Invalid username or password.",
            "username_taken" => "That username is already taken.",
            "invalid_invite" => "The invite code is invalid.",
            "invite_required" => "An invite code is required for this server.",
            "invite_expired" => "This invite code has expired.",
            "invite_revoked" => "This invite code has been revoked.",
            "invite_exhausted" => "This invite code has reached its usage limit.",
            "local_accounts_disabled" => "Local accounts are disabled on this server.",
            "passphrase_required" => "A server passphrase is required.",
            "invalid_passphrase" => "The server passphrase is incorrect.",
            "invalid_request" or "invalid_input" => "Please check your details and try again.",
            "rate_limited" => "Too many attempts. Please wait and try again.",
            "auth_unavailable" => "Authentication is temporarily unavailable on this server.",
            "federation_not_implemented" => "External sign-in is not supported on this server.",
            "unauthorized" => "Your session is not authorized. Please sign in again.",
            _ => $"Authentication failed (HTTP {(int)apiEx.StatusCode}).",
        };
    }
}

/// <summary>Pure, offline-testable policy helpers for <c>AccountAuthDialog</c> (mirrors Apple <c>AccountAuthSheetLogic</c>).</summary>
public static class AccountAuthDialogLogic
{
    public static IReadOnlyList<AccountAuthMode> AvailableModes(ServerInfo? serverInfo)
    {
        string? mode = serverInfo?.NormalizedAuthMode;
        if (serverInfo?.AreLocalAccountsExplicitlyDisabled == true)
        {
            return string.Equals(mode, "passphrase", StringComparison.Ordinal)
                ? [AccountAuthMode.Passphrase, AccountAuthMode.Invite]
                : [AccountAuthMode.Invite, AccountAuthMode.Passphrase];
        }

        return
        [
            AccountAuthMode.LocalLogin,
            AccountAuthMode.LocalRegister,
            AccountAuthMode.Invite,
            AccountAuthMode.Passphrase,
        ];
    }

    public static AccountAuthMode DefaultMode(ServerInfo? serverInfo)
    {
        IReadOnlyList<AccountAuthMode> available = AvailableModes(serverInfo);
        string? mode = serverInfo?.NormalizedAuthMode;
        if (serverInfo?.AreLocalAccountsExplicitlyDisabled == true)
        {
            return available[0];
        }

        if (string.Equals(mode, "invite_only", StringComparison.Ordinal)
            && available.Contains(AccountAuthMode.Invite))
        {
            return AccountAuthMode.Invite;
        }

        if (string.Equals(mode, "passphrase", StringComparison.Ordinal)
            && available.Contains(AccountAuthMode.Passphrase))
        {
            return AccountAuthMode.Passphrase;
        }

        return available[0];
    }

    public static bool RequiresInviteOnRegister(ServerInfo? serverInfo) =>
        serverInfo?.RequiresInviteForAccountRegistration == true;

    public static bool RequiresPassphraseOnRegister(ServerInfo? serverInfo) =>
        serverInfo?.RequiresPassphraseForAccountRegistration == true;

    public static bool CanSubmit(
        AccountAuthMode mode,
        ServerInfo? serverInfo,
        string? username,
        string? password,
        string? inviteCode,
        string? passphrase)
    {
        string trimmedInvite = (inviteCode ?? string.Empty).Trim();
        string trimmedPassphrase = (passphrase ?? string.Empty).Trim();
        return mode switch
        {
            AccountAuthMode.LocalLogin =>
                serverInfo?.AreLocalAccountsExplicitlyDisabled != true
                && AccountAuthValidation.NormalizeUsername(username).Length > 0
                && !string.IsNullOrEmpty(password),
            AccountAuthMode.LocalRegister =>
                serverInfo?.AreLocalAccountsExplicitlyDisabled != true
                && AccountAuthValidation.ValidateUsername(username) is null
                && AccountAuthValidation.ValidateRegistrationPassword(password) is null
                && (!RequiresInviteOnRegister(serverInfo) || trimmedInvite.Length > 0)
                && (!RequiresPassphraseOnRegister(serverInfo) || trimmedPassphrase.Length > 0),
            AccountAuthMode.Invite => trimmedInvite.Length > 0,
            AccountAuthMode.Passphrase => trimmedPassphrase.Length > 0,
            _ => false,
        };
    }

    public static AuthSessionRequest BuildRequest(
        AccountAuthMode mode,
        ServerInfo? serverInfo,
        string? username,
        string? password,
        string? displayName,
        string? inviteCode,
        string? passphrase)
    {
        string? cleanDisplayName = NonEmptyTrimmed(displayName);
        string? cleanUsername = NonEmptyTrimmed(AccountAuthValidation.NormalizeUsername(username));
        string? cleanInvite = NonEmptyTrimmed(inviteCode);
        string? cleanPassphrase = NonEmptyTrimmed(passphrase);

        return mode switch
        {
            AccountAuthMode.LocalLogin => new AuthSessionRequest(
                Mode: AccountAuthMode.LocalLogin.ToWireValue(),
                DisplayName: cleanDisplayName,
                Username: cleanUsername,
                Password: password),
            AccountAuthMode.LocalRegister => new AuthSessionRequest(
                Mode: AccountAuthMode.LocalRegister.ToWireValue(),
                DisplayName: cleanDisplayName,
                Passphrase: RequiresPassphraseOnRegister(serverInfo) ? cleanPassphrase : null,
                InviteCode: RequiresInviteOnRegister(serverInfo) ? cleanInvite : null,
                Username: cleanUsername,
                Password: password),
            AccountAuthMode.Invite => new AuthSessionRequest(
                Mode: AccountAuthMode.Invite.ToWireValue(),
                DisplayName: cleanDisplayName,
                InviteCode: cleanInvite),
            AccountAuthMode.Passphrase => new AuthSessionRequest(
                Mode: AccountAuthMode.Passphrase.ToWireValue(),
                DisplayName: cleanDisplayName,
                Passphrase: cleanPassphrase),
            _ => throw new ArgumentOutOfRangeException(nameof(mode), mode, null),
        };
    }

    public static string LocalAccountsDisabledNotice(ServerInfo? serverInfo) =>
        serverInfo?.NormalizedAuthMode switch
        {
            "invite_only" => "Local accounts are disabled on this server. Redeem an invite code to sign in.",
            "passphrase" => "Local accounts are disabled on this server. Enter the server passphrase to sign in.",
            _ => "Local accounts are disabled on this server. Use an invite code or server passphrase instead.",
        };

    public static string SubmitButtonTitle(AccountAuthMode mode) => mode switch
    {
        AccountAuthMode.LocalLogin => "Sign In",
        AccountAuthMode.LocalRegister => "Create Account",
        AccountAuthMode.Invite => "Redeem Invite",
        AccountAuthMode.Passphrase => "Continue",
        _ => "Sign In",
    };

    private static string? NonEmptyTrimmed(string? raw)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        return trimmed.Length == 0 ? null : trimmed;
    }
}

/// <summary>Outcome of an operator token authentication attempt in <see cref="OperatorAuthPolicy"/>.</summary>
public sealed record OperatorAuthResult(
    bool Succeeded,
    AdminSessionResponse? Session = null,
    string? ErrorMessage = null,
    bool ShortCircuitedUnavailable = false,
    bool ShortCircuitedNotFound = false);

/// <summary>
/// Pure, offline-testable Operator Token capability gate and HTTP <c>404</c> short-circuit helper
/// shared by <c>ModerationConsoleDialog</c> and unit tests.
/// </summary>
public static class OperatorAuthPolicy
{
    public const string DefaultMenuLabel = "Moderation Console…";
    public const string UnavailableMenuLabel = "Operator Sign In (Unavailable)…";

    public static bool IsExplicitlyUnavailable(ServerInfo? serverInfo) =>
        serverInfo?.AdminApiAvailable == false;

    public static string MenuLabel(ServerInfo? serverInfo) =>
        IsExplicitlyUnavailable(serverInfo) ? UnavailableMenuLabel : DefaultMenuLabel;

    public static async Task<OperatorAuthResult> AuthenticateOperatorAsync(
        MumboApiClient apiClient,
        string? enteredToken,
        ServerInfo? serverInfo,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(apiClient);

        if (IsExplicitlyUnavailable(serverInfo))
        {
            return new OperatorAuthResult(
                Succeeded: false,
                ErrorMessage: AccountAuthCopy.AdminApiUnavailableMessage,
                ShortCircuitedUnavailable: true);
        }

        string trimmed = (enteredToken ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            return new OperatorAuthResult(
                Succeeded: false,
                ErrorMessage: "Enter a valid operator bearer token.");
        }

        try
        {
            AdminSessionResponse session = await apiClient
                .AdminLoginAsync(trimmed, cancellationToken)
                .ConfigureAwait(false);
            return new OperatorAuthResult(Succeeded: true, Session: session);
        }
        catch (Exception ex) when (AccountAuthCopy.IsAdminApiNotFoundError(ex))
        {
            return new OperatorAuthResult(
                Succeeded: false,
                ErrorMessage: AccountAuthCopy.AdminApiNotFoundMessage,
                ShortCircuitedNotFound: true);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            return new OperatorAuthResult(
                Succeeded: false,
                ErrorMessage: ModerationErrorFormatter.FormatError(ex, trimmed));
        }
    }
}

/// <summary>Pure, offline-testable state snapshot for the workspace sidebar footer.</summary>
public sealed record SidebarFooterActionState(
    bool ShowSignInButton,
    bool ShowLeaveServerButton,
    bool ShowVaultLockedIndicator,
    string StatusDisplayLabel,
    string LeaveServerLabel,
    string LeaveServerTooltip);

/// <summary>
/// Pure policy resolving sidebar footer visibility and display labels for Guests,
/// signed-in accounts, and locked-vault states. Always keeps <c>Leave Server</c>
/// visible when connected (separate from destructive <c>Sign Out</c>).
/// </summary>
public static class SidebarFooterPolicy
{
    public static SidebarFooterActionState Resolve(
        bool isConnected,
        bool isSignedInAccount,
        bool isCredentialStoreLocked,
        string? displayName,
        string? username,
        string? userId,
        string? serverName)
    {
        if (!isConnected)
        {
            return new SidebarFooterActionState(
                ShowSignInButton: false,
                ShowLeaveServerButton: false,
                ShowVaultLockedIndicator: false,
                StatusDisplayLabel: "Disconnected",
                LeaveServerLabel: AccountAuthCopy.LeaveServerLabel,
                LeaveServerTooltip: AccountAuthCopy.DisconnectFromServerTooltip);
        }

        string label = ResolvedIdentitySummary.ResolvePreferredDisplayLabel(
            displayName,
            username,
            userId,
            isGuest: !isSignedInAccount);
        string statusText = string.IsNullOrWhiteSpace(serverName)
            ? label
            : $"{label} · {serverName.Trim()}";

        return new SidebarFooterActionState(
            ShowSignInButton: !isSignedInAccount,
            ShowLeaveServerButton: true,
            ShowVaultLockedIndicator: isCredentialStoreLocked,
            StatusDisplayLabel: statusText,
            LeaveServerLabel: AccountAuthCopy.LeaveServerLabel,
            LeaveServerTooltip: AccountAuthCopy.DisconnectFromServerTooltip);
    }
}

/// <summary>Pure formatting helpers suppressing raw <c>usr_...</c> IDs across DM chrome and Welcome server cards.</summary>
public static class DirectMessageDisplayHelper
{
    public static string ResolveTitle(string? displayName, string? username, string? peerIdentity) =>
        ResolvedIdentitySummary.ResolvePreferredDisplayLabel(
            displayName,
            username,
            peerIdentity,
            isGuest: !ResolvedIdentitySummary.IsAccountUserId(peerIdentity));

    public static string ResolveSubtitle(string? username, string? peerIdentity, bool isOnline)
    {
        string presence = isOnline ? "Online" : "Offline";
        string? handle = ResolvedIdentitySummary.ResolvePreferredHandle(username, peerIdentity);
        return handle is null ? presence : $"@{handle} · {presence}";
    }

    public static string FormatWelcomeServerMeta(ServerBookmark bookmark, ResolvedIdentitySummary? savedIdentity = null)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        bool useSavedAccount = savedIdentity is { IsSignedInAccount: true }
            && ServerUrlNormalizer.TryCredentialScopeKey(bookmark.BaseUrl, out string canon)
            && string.Equals(savedIdentity.CanonicalServerUrl, canon, StringComparison.Ordinal);

        string label = useSavedAccount
            ? savedIdentity!.PreferredDisplayLabel
            : bookmark.PreferredDisplayLabel;
        string? handle = useSavedAccount
            ? savedIdentity!.PreferredHandle
            : ResolvedIdentitySummary.ResolvePreferredHandle(bookmark.SavedUsername, bookmark.Identity);

        if (handle is not null && !string.Equals(handle, label, StringComparison.OrdinalIgnoreCase))
        {
            return $"{label} (@{handle}) · {bookmark.BaseUrl}";
        }

        return $"{label} · {bookmark.BaseUrl}";
    }
}
