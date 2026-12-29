package com.mumbo.feature.channels.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Login
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Verified
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.mumbo.core.network.AccountAuthMode
import com.mumbo.core.network.AccountAuthValidation
import com.mumbo.core.network.AuthSessionRequest
import com.mumbo.core.network.ServerInfo
import com.mumbo.feature.channels.MentionsAndDmPolicy
import com.mumbo.feature.channels.ReadReceiptPolicy
import com.mumbo.feature.channels.ResolvedAccountSummary

/**
 * Pure, offline-testable policy helpers for [AccountAuthSheet] replicating Apple's
 * `AccountAuthSheetLogic` (`docs/ui-reference/account-auth-and-dm-access/README.md`).
 */
object AccountAuthSheetLogic {
    fun availableModes(serverInfo: ServerInfo?): List<AccountAuthMode> {
        val mode = serverInfo?.normalizedAuthMode
        if (serverInfo?.areLocalAccountsExplicitlyDisabled == true) {
            return if (mode == "passphrase") {
                listOf(AccountAuthMode.PASSPHRASE, AccountAuthMode.INVITE)
            } else {
                listOf(AccountAuthMode.INVITE, AccountAuthMode.PASSPHRASE)
            }
        }
        return listOf(
            AccountAuthMode.LOCAL_LOGIN,
            AccountAuthMode.LOCAL_REGISTER,
            AccountAuthMode.INVITE,
            AccountAuthMode.PASSPHRASE,
        )
    }

    fun defaultMode(serverInfo: ServerInfo?): AccountAuthMode {
        val available = availableModes(serverInfo)
        val mode = serverInfo?.normalizedAuthMode
        if (serverInfo?.areLocalAccountsExplicitlyDisabled == true) {
            return available.firstOrNull() ?: AccountAuthMode.INVITE
        }
        if (mode == "invite_only" && AccountAuthMode.INVITE in available) {
            return AccountAuthMode.INVITE
        }
        if (mode == "passphrase" && AccountAuthMode.PASSPHRASE in available) {
            return AccountAuthMode.PASSPHRASE
        }
        return available.firstOrNull() ?: AccountAuthMode.LOCAL_LOGIN
    }

    fun requiresInviteOnRegister(serverInfo: ServerInfo?): Boolean =
        serverInfo?.requiresInviteForAccountRegistration == true

    fun requiresPassphraseOnRegister(serverInfo: ServerInfo?): Boolean =
        serverInfo?.requiresPassphraseForAccountRegistration == true

    fun validationError(
        mode: AccountAuthMode,
        serverInfo: ServerInfo?,
        username: String,
        password: String,
        inviteCode: String,
        passphrase: String,
    ): String? {
        val trimmedInvite = inviteCode.trim()
        val trimmedPassphrase = passphrase.trim()
        return when (mode) {
            AccountAuthMode.LOCAL_LOGIN -> {
                if (serverInfo?.areLocalAccountsExplicitlyDisabled == true) {
                    return "Local accounts are disabled on this server."
                }
                when {
                    AccountAuthValidation.normalizedUsername(username).isEmpty() ->
                        "Enter your username."
                    password.isEmpty() ->
                        "Enter your password."
                    else -> null
                }
            }

            AccountAuthMode.LOCAL_REGISTER -> {
                if (serverInfo?.areLocalAccountsExplicitlyDisabled == true) {
                    return "Local accounts are disabled on this server."
                }
                AccountAuthValidation.validateUsername(username)
                    ?: AccountAuthValidation.validateRegistrationPassword(password)
                    ?: if (requiresInviteOnRegister(serverInfo) && trimmedInvite.isEmpty()) {
                        "An invite code is required for this server."
                    } else if (requiresPassphraseOnRegister(serverInfo) && trimmedPassphrase.isEmpty()) {
                        "A server passphrase is required."
                    } else {
                        null
                    }
            }

            AccountAuthMode.INVITE -> if (trimmedInvite.isEmpty()) {
                "Enter an invite code."
            } else {
                null
            }

            AccountAuthMode.PASSPHRASE -> if (trimmedPassphrase.isEmpty()) {
                "Enter the server passphrase."
            } else {
                null
            }
        }
    }

    fun canSubmit(
        mode: AccountAuthMode,
        serverInfo: ServerInfo?,
        username: String,
        password: String,
        inviteCode: String,
        passphrase: String,
    ): Boolean = validationError(
        mode = mode,
        serverInfo = serverInfo,
        username = username,
        password = password,
        inviteCode = inviteCode,
        passphrase = passphrase,
    ) == null

    fun makeRequest(
        mode: AccountAuthMode,
        serverInfo: ServerInfo?,
        username: String,
        password: String,
        displayName: String,
        inviteCode: String,
        passphrase: String,
    ): AuthSessionRequest {
        val cleanDisplayName = displayName.trim().takeIf { it.isNotEmpty() }
        val cleanUsername = AccountAuthValidation.normalizedUsername(username).takeIf { it.isNotEmpty() }
        val cleanInvite = inviteCode.trim().takeIf { it.isNotEmpty() }
        val cleanPassphrase = passphrase.trim().takeIf { it.isNotEmpty() }
        return when (mode) {
            AccountAuthMode.LOCAL_LOGIN -> AuthSessionRequest(
                mode = AccountAuthMode.LOCAL_LOGIN.wireValue,
                displayName = cleanDisplayName,
                username = cleanUsername,
                password = password,
            )

            AccountAuthMode.LOCAL_REGISTER -> AuthSessionRequest(
                mode = AccountAuthMode.LOCAL_REGISTER.wireValue,
                displayName = cleanDisplayName,
                passphrase = if (requiresPassphraseOnRegister(serverInfo)) cleanPassphrase else null,
                inviteCode = if (requiresInviteOnRegister(serverInfo)) cleanInvite else null,
                username = cleanUsername,
                password = password,
            )

            AccountAuthMode.INVITE -> AuthSessionRequest(
                mode = AccountAuthMode.INVITE.wireValue,
                displayName = cleanDisplayName,
                inviteCode = cleanInvite,
            )

            AccountAuthMode.PASSPHRASE -> AuthSessionRequest(
                mode = AccountAuthMode.PASSPHRASE.wireValue,
                displayName = cleanDisplayName,
                passphrase = cleanPassphrase,
            )
        }
    }

    fun modeLabel(mode: AccountAuthMode, isChinese: Boolean): String = when (mode) {
        AccountAuthMode.LOCAL_LOGIN -> if (isChinese) "登录" else "Sign In"
        AccountAuthMode.LOCAL_REGISTER -> if (isChinese) "创建账号" else "Create Account"
        AccountAuthMode.INVITE -> if (isChinese) "邀请码" else "Invite Code"
        AccountAuthMode.PASSPHRASE -> if (isChinese) "口令" else "Passphrase"
    }

    fun submitButtonLabel(mode: AccountAuthMode, isChinese: Boolean): String = when (mode) {
        AccountAuthMode.LOCAL_LOGIN -> if (isChinese) "登录" else "Sign In"
        AccountAuthMode.LOCAL_REGISTER -> if (isChinese) "创建账号" else "Create Account"
        AccountAuthMode.INVITE -> if (isChinese) "兑换邀请码" else "Redeem Invite"
        AccountAuthMode.PASSPHRASE -> if (isChinese) "继续" else "Continue"
    }

    fun localDisabledNotice(serverInfo: ServerInfo?, isChinese: Boolean): String =
        if (serverInfo?.normalizedAuthMode == "passphrase") {
            if (isChinese) {
                "此服务器已禁用本地账号，请输入服务器口令以登录。"
            } else {
                "Local accounts are disabled on this server. Enter the server passphrase to sign in."
            }
        } else {
            if (isChinese) {
                "此服务器已禁用本地账号，请兑换邀请码以登录。"
            } else {
                "Local accounts are disabled on this server. Redeem an invite code to sign in."
            }
        }
}

/**
 * Native Material 3 / Liquid Glass sheet for Sign In, Create Account, Invite Code, and Passphrase.
 * Faithfully replicates `AccountAuthSheet.swift` per `docs/ui-reference/account-auth-and-dm-access/README.md`.
 * Clears all secret fields immediately on submit, mode switch, cancel, and dispose.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AccountAuthSheet(
    serverInfo: ServerInfo?,
    defaultDisplayName: String = "",
    isSubmitting: Boolean = false,
    errorMessage: String? = null,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    onClearError: () -> Unit = {},
    onSubmit: (AuthSessionRequest) -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded

    val availableModes = remember(serverInfo?.authMode, serverInfo?.allowLocalAccounts) {
        AccountAuthSheetLogic.availableModes(serverInfo)
    }
    var selectedMode by remember(serverInfo?.authMode, serverInfo?.allowLocalAccounts) {
        mutableStateOf(AccountAuthSheetLogic.defaultMode(serverInfo))
    }
    var username by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var displayName by remember(defaultDisplayName) { mutableStateOf(defaultDisplayName) }
    var inviteCode by remember { mutableStateOf("") }
    var passphrase by remember { mutableStateOf("") }
    var localValidationError by remember { mutableStateOf<String?>(null) }

    fun clearSecrets() {
        password = ""
        inviteCode = ""
        passphrase = ""
    }

    DisposableEffect(Unit) {
        onDispose {
            clearSecrets()
        }
    }

    val activeMode = if (selectedMode in availableModes) {
        selectedMode
    } else {
        availableModes.firstOrNull() ?: AccountAuthMode.INVITE
    }
    val canSubmit = !isSubmitting && AccountAuthSheetLogic.canSubmit(
        mode = activeMode,
        serverInfo = serverInfo,
        username = username,
        password = password,
        inviteCode = inviteCode,
        passphrase = passphrase,
    )
    val displayError = errorMessage ?: localValidationError

    val handleDismiss = {
        clearSecrets()
        localValidationError = null
        onClearError()
        onDismiss()
    }

    val handleSubmit = {
        val validation = AccountAuthSheetLogic.validationError(
            mode = activeMode,
            serverInfo = serverInfo,
            username = username,
            password = password,
            inviteCode = inviteCode,
            passphrase = passphrase,
        )
        if (validation != null) {
            localValidationError = validation
        } else {
            val request = AccountAuthSheetLogic.makeRequest(
                mode = activeMode,
                serverInfo = serverInfo,
                username = username,
                password = password,
                displayName = displayName,
                inviteCode = inviteCode,
                passphrase = passphrase,
            )
            // Clear sensitive inputs immediately before invoking async submission.
            clearSecrets()
            localValidationError = null
            onClearError()
            onSubmit(request)
        }
    }

    ModalBottomSheet(
        onDismissRequest = handleDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(palette, isExpanded = isExpanded, reducedTransparency = reducedTransparency),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                text = if (isChinese) "登录 / 创建账号" else "Sign In / Create Account",
                style = MaterialTheme.typography.titleLarge,
                color = palette.labelPrimary,
                textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth(),
            )

            // Mode selector (replicated Apple segmented picker)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(glassCapsuleShape())
                    .background(palette.systemGray5)
                    .padding(3.dp)
                    .semantics {
                        contentDescription = if (isChinese) "认证方式" else "Authentication Method"
                    },
                horizontalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                availableModes.forEach { mode ->
                    val isSelected = mode == activeMode
                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier
                            .weight(1f)
                            .clip(glassCapsuleShape())
                            .background(if (isSelected) palette.glassElevated else Color.Transparent)
                            .clickable(enabled = !isSubmitting) {
                                if (mode != activeMode) {
                                    selectedMode = mode
                                    clearSecrets()
                                    localValidationError = null
                                    onClearError()
                                }
                            }
                            .semantics {
                                role = Role.Tab
                                selected = isSelected
                            }
                            .padding(vertical = 8.dp, horizontal = 4.dp),
                    ) {
                        Text(
                            text = AccountAuthSheetLogic.modeLabel(mode, isChinese),
                            style = MaterialTheme.typography.labelSmall.copy(
                                fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                            ),
                            color = if (isSelected) palette.labelPrimary else palette.labelSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }

            if (serverInfo?.areLocalAccountsExplicitlyDisabled == true) {
                SettingsGlassGroup {
                    Row(
                        verticalAlignment = Alignment.Top,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Info,
                            contentDescription = null,
                            tint = palette.labelSecondary,
                            modifier = Modifier
                                .padding(top = 2.dp)
                                .size(16.dp),
                        )
                        Text(
                            text = AccountAuthSheetLogic.localDisabledNotice(serverInfo, isChinese),
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.labelSecondary,
                        )
                    }
                }
            }

            SettingsGlassGroup {
                val fieldColors = OutlinedTextFieldDefaults.colors(
                    focusedBorderColor = palette.accentBlue,
                    unfocusedBorderColor = palette.glassBorder,
                    focusedTextColor = palette.labelPrimary,
                    unfocusedTextColor = palette.labelPrimary,
                )

                if (activeMode == AccountAuthMode.LOCAL_LOGIN || activeMode == AccountAuthMode.LOCAL_REGISTER) {
                    OutlinedTextField(
                        value = username,
                        onValueChange = {
                            username = it
                            localValidationError = null
                            onClearError()
                        },
                        label = { Text(if (isChinese) "用户名" else "Username") },
                        singleLine = true,
                        enabled = !isSubmitting,
                        keyboardOptions = KeyboardOptions(
                            keyboardType = KeyboardType.Ascii,
                            imeAction = ImeAction.Next,
                        ),
                        colors = fieldColors,
                        modifier = Modifier
                            .fillMaxWidth()
                            .semantics {
                                contentDescription = if (isChinese) "用户名" else "Username"
                            },
                    )
                    OutlinedTextField(
                        value = password,
                        onValueChange = {
                            password = it
                            localValidationError = null
                            onClearError()
                        },
                        label = { Text(if (isChinese) "密码" else "Password") },
                        supportingText = if (activeMode == AccountAuthMode.LOCAL_REGISTER) {
                            { Text(if (isChinese) "至少 8 个字符" else "At least 8 characters") }
                        } else {
                            null
                        },
                        singleLine = true,
                        enabled = !isSubmitting,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(
                            keyboardType = KeyboardType.Password,
                            imeAction = ImeAction.Next,
                        ),
                        colors = fieldColors,
                        modifier = Modifier
                            .fillMaxWidth()
                            .semantics {
                                contentDescription = if (isChinese) "密码" else "Password"
                            },
                    )
                }

                if (activeMode == AccountAuthMode.INVITE ||
                    (activeMode == AccountAuthMode.LOCAL_REGISTER && AccountAuthSheetLogic.requiresInviteOnRegister(serverInfo))
                ) {
                    OutlinedTextField(
                        value = inviteCode,
                        onValueChange = {
                            inviteCode = it
                            localValidationError = null
                            onClearError()
                        },
                        label = { Text(if (isChinese) "邀请码" else "Invite Code") },
                        singleLine = true,
                        enabled = !isSubmitting,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(
                            keyboardType = KeyboardType.Password,
                            imeAction = ImeAction.Next,
                        ),
                        colors = fieldColors,
                        modifier = Modifier
                            .fillMaxWidth()
                            .semantics {
                                contentDescription = if (isChinese) "邀请码" else "Invite Code"
                            },
                    )
                }

                if (activeMode == AccountAuthMode.PASSPHRASE ||
                    (activeMode == AccountAuthMode.LOCAL_REGISTER && AccountAuthSheetLogic.requiresPassphraseOnRegister(serverInfo))
                ) {
                    OutlinedTextField(
                        value = passphrase,
                        onValueChange = {
                            passphrase = it
                            localValidationError = null
                            onClearError()
                        },
                        label = { Text(if (isChinese) "服务器口令" else "Server Passphrase") },
                        singleLine = true,
                        enabled = !isSubmitting,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(
                            keyboardType = KeyboardType.Password,
                            imeAction = ImeAction.Next,
                        ),
                        colors = fieldColors,
                        modifier = Modifier
                            .fillMaxWidth()
                            .semantics {
                                contentDescription = if (isChinese) "服务器口令" else "Server Passphrase"
                            },
                    )
                }

                OutlinedTextField(
                    value = displayName,
                    onValueChange = { displayName = it },
                    label = {
                        Text(if (isChinese) "显示名称（可选）" else "Display Name (Optional)")
                    },
                    singleLine = true,
                    enabled = !isSubmitting,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                    colors = fieldColors,
                    modifier = Modifier
                        .fillMaxWidth()
                        .semantics {
                            contentDescription = if (isChinese) "显示名称（可选）" else "Display Name (Optional)"
                        },
                )
            }

            if (!displayError.isNullOrBlank()) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 4.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.ErrorOutline,
                        contentDescription = null,
                        tint = palette.dangerRed,
                        modifier = Modifier.size(16.dp),
                    )
                    Text(
                        text = displayError,
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.dangerRed,
                    )
                }
            }

            Text(
                text = if (isChinese) {
                    "凭据仅通过加密的 Android Keystore 保存在本机，不会写入明文配置或日志。"
                } else {
                    "Session tokens are stored encrypted in Android Keystore inside app-private no-backup storage."
                },
                style = MaterialTheme.typography.labelSmall,
                color = palette.labelTertiary,
                modifier = Modifier.padding(horizontal = 4.dp),
            )

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(
                    onClick = handleDismiss,
                    enabled = !isSubmitting,
                    modifier = Modifier.weight(1f),
                ) {
                    Text(
                        text = if (isChinese) "取消" else "Cancel",
                        color = palette.labelSecondary,
                    )
                }
                Button(
                    onClick = handleSubmit,
                    enabled = canSubmit,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.accentBlue,
                        contentColor = Color.White,
                    ),
                    modifier = Modifier.weight(1.4f),
                ) {
                    if (isSubmitting) {
                        CircularProgressIndicator(
                            color = Color.White,
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(modifier = Modifier.width(8.dp))
                    }
                    Text(text = AccountAuthSheetLogic.submitButtonLabel(activeMode, isChinese))
                }
            }
        }
    }
}

/**
 * Static inline banner rendered above the DM composer when a guest cannot send direct messages
 * (`guest_direct_messages == false` or after HTTP `403 account_required`).
 * Strictly static chrome — zero blur or refraction shaders.
 */
@Composable
fun GuestDirectMessageBanner(
    onSignIn: () -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val accent = if (palette.isDark) Color(0xFF93C5FD) else Color(0xFF1D4ED8)
    val bgColor = accent.copy(alpha = if (palette.isDark) 0.14f else 0.08f)
    val borderColor = accent.copy(alpha = if (palette.isDark) 0.34f else 0.24f)
    val shape = glassRoundedShape(12.dp)
    val copy = if (isChinese) "发送私信需要先登录账号。" else MentionsAndDmPolicy.ACCOUNT_REQUIRED_DM_ERROR
    val ctaLabel = if (isChinese) "登录" else "Sign In"

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(bgColor)
            .border(1.dp, borderColor, shape)
            .padding(horizontal = 12.dp, vertical = 8.dp),
    ) {
        Icon(
            imageVector = Icons.Default.Lock,
            contentDescription = null,
            tint = accent,
            modifier = Modifier.size(16.dp),
        )
        Text(
            text = copy,
            style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.Medium),
            color = palette.labelPrimary,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        Button(
            onClick = onSignIn,
            colors = ButtonDefaults.buttonColors(
                containerColor = palette.accentBlue,
                contentColor = Color.White,
            ),
            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
            modifier = Modifier
                .heightIn(min = 30.dp)
                .semantics { contentDescription = ctaLabel },
        ) {
            Text(
                text = ctaLabel,
                style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.SemiBold),
            )
        }
    }
}

/**
 * Compact static sidebar/workspace identity footer (Entrypoint 1) replicating Apple's
 * `MumboRootView.sidebarFooter` (`docs/ui-reference/account-auth-and-dm-access/README.md`).
 * Strictly static chrome outside scrolling `LazyColumn` rows — zero blur/refraction shaders.
 */
@Composable
fun AccountIdentityFooter(
    effectiveLocalIdentity: String?,
    activeAuthAccount: ResolvedAccountSummary?,
    isAuthSessionLocked: Boolean,
    onOpenAccountAuth: () -> Unit,
    onSignOutAccount: () -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    var showSignOutConfirm by remember { mutableStateOf(false) }
    val signedIn = activeAuthAccount?.takeIf { it.isSignedInAccount }

    Column(modifier = modifier.fillMaxWidth()) {
        HorizontalDivider(color = palette.glassBorder)
        Surface(
            color = palette.secondaryBackground.copy(alpha = if (palette.isDark) 0.72f else 0.88f),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 10.dp, vertical = 8.dp),
            ) {
                val icon = when {
                    isAuthSessionLocked -> Icons.Default.Lock
                    signedIn != null -> Icons.Default.Verified
                    else -> Icons.Default.Person
                }
                val iconTint = when {
                    isAuthSessionLocked -> palette.warningOrange
                    signedIn != null -> palette.accentBlue
                    else -> palette.labelSecondary
                }
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = iconTint,
                    modifier = Modifier.size(16.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = when {
                            isAuthSessionLocked -> if (isChinese) "会话已锁定" else "Session Locked"
                            signedIn != null -> signedIn.displayName
                            else -> if (isChinese) "访客" else "Guest"
                        },
                        style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold),
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    val secondaryId = signedIn?.username?.takeIf { it.isNotBlank() }?.let { "@$it" }
                        ?: effectiveLocalIdentity.orEmpty()
                    if (secondaryId.isNotBlank()) {
                        Text(
                            text = secondaryId,
                            style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                            color = palette.labelTertiary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                if (signedIn != null) {
                    TextButton(
                        onClick = { showSignOutConfirm = true },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 2.dp),
                        modifier = Modifier.heightIn(min = 28.dp),
                    ) {
                        Text(
                            text = if (isChinese) "退出登录" else "Sign Out",
                            style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.Medium),
                            color = palette.dangerRed,
                        )
                    }
                } else {
                    val signInLabel = if (isChinese) "登录" else "Sign In"
                    Button(
                        onClick = onOpenAccountAuth,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = palette.accentBlue,
                            contentColor = Color.White,
                        ),
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 2.dp),
                        modifier = Modifier
                            .heightIn(min = 28.dp)
                            .semantics { contentDescription = signInLabel },
                    ) {
                        Icon(
                            imageVector = Icons.Default.Login,
                            contentDescription = null,
                            modifier = Modifier.size(13.dp),
                        )
                        Spacer(modifier = Modifier.width(4.dp))
                        Text(
                            text = signInLabel,
                            style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.SemiBold),
                        )
                    }
                }
            }
        }
    }

    if (showSignOutConfirm) {
        AlertDialog(
            onDismissRequest = { showSignOutConfirm = false },
            containerColor = palette.secondaryBackground,
            title = {
                Text(
                    text = if (isChinese) "退出登录？" else "Sign Out?",
                    color = palette.labelPrimary,
                )
            },
            text = {
                Text(
                    text = if (isChinese) {
                        "将撤销当前会话并清除本机加密保存的登录凭据。"
                    } else {
                        "This revokes your active session and clears stored credentials on this device."
                    },
                    color = palette.labelSecondary,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showSignOutConfirm = false
                        onSignOutAccount()
                    },
                ) {
                    Text(
                        text = if (isChinese) "退出登录" else "Sign Out",
                        color = palette.dangerRed,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { showSignOutConfirm = false }) {
                    Text(
                        text = if (isChinese) "取消" else "Cancel",
                        color = palette.labelSecondary,
                    )
                }
            },
        )
    }
}
