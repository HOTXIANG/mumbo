using System.Globalization;
using Microsoft.Windows.ApplicationModel.Resources;

namespace Mumbo.Windows.Services;

/// <summary>
/// Bilingual (<c>en-US</c> and <c>zh-CN</c>/<c>zh-Hans</c>) string resolver for
/// Account Sign-In/Register, Guest DM access notices, and Operator Token UX.
/// Reads WinUI 3 <c>Resources.resw</c> entries when available and falls back cleanly
/// to built-in strings on unpackaged or constrained hosts.
/// </summary>
public static class AccountAuthLocalization
{
    private static readonly IReadOnlyDictionary<string, string> EnStrings =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["AuthDialogTitle"] = "Account",
            ["AuthSignIn"] = "Sign In",
            ["AuthSignInOrRegister"] = "Sign In / Create Account",
            ["AuthCreateAccount"] = "Create Account",
            ["AuthInviteCode"] = "Invite Code",
            ["AuthPassphrase"] = "Passphrase",
            ["AuthServerPassphrase"] = "Server Passphrase",
            ["AuthRedeemInvite"] = "Redeem Invite",
            ["AuthContinue"] = "Continue",
            ["AuthSignOut"] = "Sign Out",
            ["AuthSignOutAndClear"] = "Sign Out & Clear Credentials",
            ["AuthLeaveServer"] = "Leave Server",
            ["AuthLeaveShort"] = "Leave",
            ["AuthDisconnectFromServer"] = "Disconnect from Server",
            ["AuthConnectionMode"] = "Connection Mode",
            ["AuthModeGuest"] = "Guest",
            ["AuthModeAccount"] = "Account",
            ["AuthRememberAccountPassword"] = "Remember account & password",
            ["AuthRememberedPassword"] = "Remembered Password",
            ["AuthRememberedPasswordLabel"] = "Remembered Password:",
            ["AuthSavedInVault"] = "Saved in secure storage",
            ["AuthNotSaved"] = "Not saved",
            ["AuthPasswordSavedPlaceholder"] = "Password (saved in secure storage)",
            ["AuthPasswordStorageNote"] = "Passwords are stored only in Windows DPAPI (CurrentUser) when enabled and are never included in bookmarks or exports.",
            ["AuthPasswordRequired"] = "Please enter your account password to sign in.",
            ["AuthPasswordPromptBody"] = "Enter your password to sign in to this account.",
            ["AuthSessionExpired"] = "Your session expired. Please sign in again.",
            ["AuthUserIdLabel"] = "User ID:",
            ["AuthUsernameLabel"] = "Username:",
            ["AuthMemberFallback"] = "Member",
            ["AuthNotSignedIn"] = "Not signed in",
            ["AuthStayConnectedAsGuest"] = "Stay Connected as Guest",
            ["AuthSignOutConfirmTitle"] = "Sign Out & Clear Credentials?",
            ["AuthSignOutConfirmBody"] = "This revokes your active session on the server and removes all stored Windows secure storage credentials (including any remembered password) for this server.",
            ["AuthCancel"] = "Cancel",
            ["AuthUsername"] = "Username",
            ["AuthPassword"] = "Password",
            ["AuthDisplayNameOptional"] = "Display Name (Optional)",
            ["AuthLocalAccountFooter"] = "Credentials are exchanged for a device session encrypted with Windows DPAPI (CurrentUser).",
            ["AuthRegisterFooter"] = "Use 3–64 characters (a–z, 0–9, '_', '-', '.') and a password of 8–128 characters.",
            ["AuthInviteFooter"] = "Redeem a single-use or multi-use invite issued by the server administrator.",
            ["AuthPassphraseFooter"] = "Enter the shared passphrase configured by the server administrator.",
            ["AuthConnectRequired"] = "Connect to a server to sign in or create an account.",
            ["AuthVaultLocked"] = "Waiting for secure storage to unlock before reconnecting.",
            ["AuthGuestDmBanner"] = "Direct messages require a signed-in account.",
            ["AuthSignInRequired"] = "Sign in required",
            ["AuthLocalDisabledInvite"] = "Local accounts are disabled on this server. Redeem an invite code to sign in.",
            ["AuthLocalDisabledPassphrase"] = "Local accounts are disabled on this server. Enter the server passphrase to sign in.",
            ["AuthLocalDisabledDefault"] = "Local accounts are disabled on this server. Use an invite code or server passphrase instead.",
            ["AuthErrInvalidCredentials"] = "Invalid username or password.",
            ["AuthErrUsernameTaken"] = "That username is already taken.",
            ["AuthErrInvalidInvite"] = "The invite code is invalid.",
            ["AuthErrInviteRequired"] = "An invite code is required for this server.",
            ["AuthErrInviteExpired"] = "This invite code has expired.",
            ["AuthErrInviteRevoked"] = "This invite code has been revoked.",
            ["AuthErrInviteExhausted"] = "This invite code has reached its usage limit.",
            ["AuthErrLocalAccountsDisabled"] = "Local accounts are disabled on this server.",
            ["AuthErrPassphraseRequired"] = "A server passphrase is required.",
            ["AuthErrInvalidPassphrase"] = "The server passphrase is incorrect.",
            ["AuthErrInvalidInput"] = "Please check your details and try again.",
            ["AuthErrRateLimited"] = "Too many attempts. Please wait and try again.",
            ["AuthErrAuthUnavailable"] = "Authentication is temporarily unavailable on this server.",
            ["AuthErrFederationNotImplemented"] = "External sign-in is not supported on this server.",
            ["AuthErrUnauthorized"] = "Your session is not authorized. Please sign in again.",
            ["AuthErrNetwork"] = "Unable to reach the server. Please check your connection and try again.",
            ["OperatorAboutHeader"] = "About Operator Tokens",
            ["OperatorAboutBody"] = "An Operator Token (MUMBO_ADMIN_BOOTSTRAP_TOKEN) is for server administration and is separate from a normal user account password.",
            ["OperatorUnavailableTitle"] = "Admin API Unavailable on This Listener",
            ["OperatorUnavailableBody"] = "Admin API is not mounted on the main client listener. Enable MUMBO_ADMIN_ENABLED=true and set MUMBO_ADMIN_LISTEN_ADDR=\"\" on the server to use Operator Token moderation here. Operator Tokens are separate from normal user account passwords.",
            ["OperatorNotFoundBody"] = "Admin API endpoint was not found (HTTP 404). It may be disabled or bound to a dedicated loopback listener (MUMBO_ADMIN_LISTEN_ADDR). Enable MUMBO_ADMIN_ENABLED=true and set MUMBO_ADMIN_LISTEN_ADDR=\"\" to expose it here.",
            ["OperatorMenuUnavailable"] = "Operator Sign In (Unavailable)…",
            ["OperatorMenuDefault"] = "Moderation Console…",
            ["OperatorTokenPlaceholder"] = "Operator Token (MUMBO_ADMIN_BOOTSTRAP_TOKEN, memory only)",
        };

    private static readonly IReadOnlyDictionary<string, string> ZhStrings =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["AuthDialogTitle"] = "账号",
            ["AuthSignIn"] = "登录",
            ["AuthSignInOrRegister"] = "登录 / 创建账号",
            ["AuthCreateAccount"] = "创建账号",
            ["AuthInviteCode"] = "邀请码",
            ["AuthPassphrase"] = "口令",
            ["AuthServerPassphrase"] = "服务器口令",
            ["AuthRedeemInvite"] = "兑换邀请码",
            ["AuthContinue"] = "继续",
            ["AuthSignOut"] = "退出登录",
            ["AuthSignOutAndClear"] = "退出登录并清除凭据",
            ["AuthLeaveServer"] = "离开服务器",
            ["AuthLeaveShort"] = "离开",
            ["AuthDisconnectFromServer"] = "断开服务器连接",
            ["AuthConnectionMode"] = "连接模式",
            ["AuthModeGuest"] = "访客",
            ["AuthModeAccount"] = "账号",
            ["AuthRememberAccountPassword"] = "记住账号与密码",
            ["AuthRememberedPassword"] = "已记住密码",
            ["AuthRememberedPasswordLabel"] = "已记住密码：",
            ["AuthSavedInVault"] = "已保存至安全存储",
            ["AuthNotSaved"] = "未保存",
            ["AuthPasswordSavedPlaceholder"] = "密码（已保存至安全存储）",
            ["AuthPasswordStorageNote"] = "启用后密码仅通过 Windows DPAPI（CurrentUser）保存在本机，绝不会写入书签或导出文件。",
            ["AuthPasswordRequired"] = "请输入账号密码以登录。",
            ["AuthPasswordPromptBody"] = "请输入密码以登录此账号。",
            ["AuthSessionExpired"] = "会话已过期，请重新登录。",
            ["AuthUserIdLabel"] = "用户 ID：",
            ["AuthUsernameLabel"] = "用户名：",
            ["AuthMemberFallback"] = "成员",
            ["AuthNotSignedIn"] = "未登录",
            ["AuthStayConnectedAsGuest"] = "以访客身份保持连接",
            ["AuthSignOutConfirmTitle"] = "退出登录并清除凭据？",
            ["AuthSignOutConfirmBody"] = "这将在服务器上注销当前会话，并清除此服务器在 Windows 安全存储中保存的所有凭据（包括已记住的密码）。",
            ["AuthCancel"] = "取消",
            ["AuthUsername"] = "用户名",
            ["AuthPassword"] = "密码",
            ["AuthDisplayNameOptional"] = "显示名称（可选）",
            ["AuthLocalAccountFooter"] = "凭据将换取设备会话，并使用 Windows DPAPI（CurrentUser）加密保存。",
            ["AuthRegisterFooter"] = "请使用 3–64 位字符（a–z、0–9、'_'、'-'、'.'）及 8–128 位密码。",
            ["AuthInviteFooter"] = "兑换服务器管理员签发的一次性或多次邀请码。",
            ["AuthPassphraseFooter"] = "输入服务器管理员配置的共享口令。",
            ["AuthConnectRequired"] = "请先连接到服务器再登录或创建账号。",
            ["AuthVaultLocked"] = "正在等待安全存储解锁后重新连接。",
            ["AuthGuestDmBanner"] = "发送私信需要先登录账号。",
            ["AuthSignInRequired"] = "需要登录",
            ["AuthLocalDisabledInvite"] = "此服务器已禁用本地账号，请兑换邀请码以登录。",
            ["AuthLocalDisabledPassphrase"] = "此服务器已禁用本地账号，请输入服务器口令以登录。",
            ["AuthLocalDisabledDefault"] = "此服务器已禁用本地账号，请改用邀请码或服务器口令登录。",
            ["AuthErrInvalidCredentials"] = "用户名或密码错误。",
            ["AuthErrUsernameTaken"] = "该用户名已被占用。",
            ["AuthErrInvalidInvite"] = "邀请码无效。",
            ["AuthErrInviteRequired"] = "此服务器需要邀请码。",
            ["AuthErrInviteExpired"] = "该邀请码已过期。",
            ["AuthErrInviteRevoked"] = "该邀请码已被吊销。",
            ["AuthErrInviteExhausted"] = "该邀请码已达到使用次数上限。",
            ["AuthErrLocalAccountsDisabled"] = "此服务器已禁用本地账号。",
            ["AuthErrPassphraseRequired"] = "需要输入服务器口令。",
            ["AuthErrInvalidPassphrase"] = "服务器口令不正确。",
            ["AuthErrInvalidInput"] = "请检查输入信息后重试。",
            ["AuthErrRateLimited"] = "尝试次数过多，请稍后再试。",
            ["AuthErrAuthUnavailable"] = "服务器身份认证服务暂不可用。",
            ["AuthErrFederationNotImplemented"] = "此服务器暂不支持外部账号登录。",
            ["AuthErrUnauthorized"] = "当前会话未授权，请重新登录。",
            ["AuthErrNetwork"] = "无法连接到服务器，请检查网络后重试。",
            ["OperatorAboutHeader"] = "关于运维令牌",
            ["OperatorAboutBody"] = "运维令牌（MUMBO_ADMIN_BOOTSTRAP_TOKEN）仅用于服务器管理，与普通用户账号密码相互独立。",
            ["OperatorUnavailableTitle"] = "此监听地址未启用管理 API",
            ["OperatorUnavailableBody"] = "管理 API 未挂载在当前客户端主监听地址上。请在服务器上启用 MUMBO_ADMIN_ENABLED=true 并设置 MUMBO_ADMIN_LISTEN_ADDR=\"\" 后再使用运维令牌管理。运维令牌与普通用户账号密码相互独立。",
            ["OperatorNotFoundBody"] = "未找到管理 API 端点（HTTP 404）。它可能已禁用，或仅绑定在独立的本地回环监听地址（MUMBO_ADMIN_LISTEN_ADDR）。请设置 MUMBO_ADMIN_ENABLED=true 与 MUMBO_ADMIN_LISTEN_ADDR=\"\" 以在此处使用。",
            ["OperatorMenuUnavailable"] = "运维登录（不可用）…",
            ["OperatorMenuDefault"] = "管理控制台…",
            ["OperatorTokenPlaceholder"] = "运维令牌（MUMBO_ADMIN_BOOTSTRAP_TOKEN，仅驻内存）",
        };

    private static readonly IReadOnlyDictionary<string, string> EnMessageToKey =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["Direct messages require a signed-in account."] = "AuthGuestDmBanner",
            ["Sign in required"] = "AuthSignInRequired",
            ["Local accounts are disabled on this server. Redeem an invite code to sign in."] = "AuthLocalDisabledInvite",
            ["Local accounts are disabled on this server. Enter the server passphrase to sign in."] = "AuthLocalDisabledPassphrase",
            ["Local accounts are disabled on this server. Use an invite code or server passphrase instead."] = "AuthLocalDisabledDefault",
            ["Invalid username or password."] = "AuthErrInvalidCredentials",
            ["That username is already taken."] = "AuthErrUsernameTaken",
            ["The invite code is invalid."] = "AuthErrInvalidInvite",
            ["An invite code is required for this server."] = "AuthErrInviteRequired",
            ["This invite code has expired."] = "AuthErrInviteExpired",
            ["This invite code has been revoked."] = "AuthErrInviteRevoked",
            ["This invite code has reached its usage limit."] = "AuthErrInviteExhausted",
            ["Local accounts are disabled on this server."] = "AuthErrLocalAccountsDisabled",
            ["A server passphrase is required."] = "AuthErrPassphraseRequired",
            ["The server passphrase is incorrect."] = "AuthErrInvalidPassphrase",
            ["Please check your details and try again."] = "AuthErrInvalidInput",
            ["Too many attempts. Please wait and try again."] = "AuthErrRateLimited",
            ["Authentication is temporarily unavailable on this server."] = "AuthErrAuthUnavailable",
            ["External sign-in is not supported on this server."] = "AuthErrFederationNotImplemented",
            ["Your session is not authorized. Please sign in again."] = "AuthErrUnauthorized",
            ["Unable to reach the server. Please check your connection and try again."] = "AuthErrNetwork",
            ["Waiting for secure storage to unlock before reconnecting."] = "AuthVaultLocked",
            ["Please enter your account password to sign in."] = "AuthPasswordRequired",
            ["Your session expired. Please sign in again."] = "AuthSessionExpired",
            ["Leave Server"] = "AuthLeaveServer",
            ["Disconnect from Server"] = "AuthDisconnectFromServer",
            ["Operator Sign In (Unavailable)…"] = "OperatorMenuUnavailable",
            ["Moderation Console…"] = "OperatorMenuDefault",
        };

    private static ResourceLoader? _loader;
    private static bool _loaderInitialized;

    public static string Get(string key)
    {
        if (string.IsNullOrEmpty(key))
        {
            return string.Empty;
        }

        string? loaded = TryLoadFromResw(key);
        if (!string.IsNullOrEmpty(loaded))
        {
            return loaded;
        }

        bool isZh = CultureInfo.CurrentUICulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase);
        IReadOnlyDictionary<string, string> table = isZh ? ZhStrings : EnStrings;
        if (table.TryGetValue(key, out string? value))
        {
            return value;
        }

        return EnStrings.TryGetValue(key, out string? fallback) ? fallback : key;
    }

    public static string TranslateStaticMessage(string englishMessage) =>
        EnMessageToKey.TryGetValue(englishMessage, out string? key)
            ? Get(key)
            : englishMessage;

    private static string? TryLoadFromResw(string key)
    {
        if (!_loaderInitialized)
        {
            _loaderInitialized = true;
            try
            {
                _loader = new ResourceLoader();
            }
            catch
            {
                _loader = null;
            }
        }

        if (_loader is null)
        {
            return null;
        }

        try
        {
            string val = _loader.GetString(key);
            return string.IsNullOrEmpty(val) ? null : val;
        }
        catch
        {
            return null;
        }
    }
}
