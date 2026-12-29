import MumboCore
import SwiftUI

/// Pure, offline-testable policy helpers for `AccountAuthSheet`.
public enum AccountAuthSheetLogic {
    public static func availableModes(for serverInfo: MumboServerInfo?) -> [MumboAccountAuthMode] {
        let mode = serverInfo?.normalizedAuthMode
        if serverInfo?.areLocalAccountsExplicitlyDisabled == true {
            if mode == "passphrase" {
                return [.passphrase, .invite]
            }
            return [.invite, .passphrase]
        }
        return [.localLogin, .localRegister, .invite, .passphrase]
    }

    public static func defaultMode(for serverInfo: MumboServerInfo?) -> MumboAccountAuthMode {
        let available = availableModes(for: serverInfo)
        let mode = serverInfo?.normalizedAuthMode
        if serverInfo?.areLocalAccountsExplicitlyDisabled == true {
            return available.first ?? .invite
        }
        if mode == "invite_only", available.contains(.invite) {
            return .invite
        }
        if mode == "passphrase", available.contains(.passphrase) {
            return .passphrase
        }
        return available.first ?? .localLogin
    }

    public static func requiresInviteOnRegister(for serverInfo: MumboServerInfo?) -> Bool {
        serverInfo?.requiresInviteForAccountRegistration == true
    }

    public static func requiresPassphraseOnRegister(for serverInfo: MumboServerInfo?) -> Bool {
        serverInfo?.requiresPassphraseForAccountRegistration == true
    }

    public static func canSubmit(
        mode: MumboAccountAuthMode,
        serverInfo: MumboServerInfo?,
        username: String,
        password: String,
        inviteCode: String,
        passphrase: String
    ) -> Bool {
        let trimmedInvite = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPassphrase = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .localLogin:
            guard serverInfo?.areLocalAccountsExplicitlyDisabled != true else { return false }
            return !MumboAccountAuthValidation.normalizedUsername(username).isEmpty && !password.isEmpty
        case .localRegister:
            guard serverInfo?.areLocalAccountsExplicitlyDisabled != true else { return false }
            if MumboAccountAuthValidation.validateUsername(username) != nil {
                return false
            }
            if MumboAccountAuthValidation.validateRegistrationPassword(password) != nil {
                return false
            }
            if requiresInviteOnRegister(for: serverInfo), trimmedInvite.isEmpty {
                return false
            }
            if requiresPassphraseOnRegister(for: serverInfo), trimmedPassphrase.isEmpty {
                return false
            }
            return true
        case .invite:
            return !trimmedInvite.isEmpty
        case .passphrase:
            return !trimmedPassphrase.isEmpty
        }
    }

    public static func makeRequest(
        mode: MumboAccountAuthMode,
        serverInfo: MumboServerInfo?,
        username: String,
        password: String,
        displayName: String,
        inviteCode: String,
        passphrase: String
    ) -> AuthSessionRequest {
        let cleanDisplayName = nonEmptyTrimmed(displayName)
        let cleanUsername = nonEmptyTrimmed(MumboAccountAuthValidation.normalizedUsername(username))
        let cleanInvite = nonEmptyTrimmed(inviteCode)
        let cleanPassphrase = nonEmptyTrimmed(passphrase)
        switch mode {
        case .localLogin:
            return AuthSessionRequest(
                mode: MumboAccountAuthMode.localLogin.rawValue,
                displayName: cleanDisplayName,
                username: cleanUsername,
                password: password
            )
        case .localRegister:
            return AuthSessionRequest(
                mode: MumboAccountAuthMode.localRegister.rawValue,
                displayName: cleanDisplayName,
                passphrase: requiresPassphraseOnRegister(for: serverInfo) ? cleanPassphrase : nil,
                inviteCode: requiresInviteOnRegister(for: serverInfo) ? cleanInvite : nil,
                username: cleanUsername,
                password: password
            )
        case .invite:
            return AuthSessionRequest(
                mode: MumboAccountAuthMode.invite.rawValue,
                displayName: cleanDisplayName,
                inviteCode: cleanInvite
            )
        case .passphrase:
            return AuthSessionRequest(
                mode: MumboAccountAuthMode.passphrase.rawValue,
                displayName: cleanDisplayName,
                passphrase: cleanPassphrase
            )
        }
    }

    public static func localAccountsDisabledNotice(for serverInfo: MumboServerInfo?) -> String {
        switch serverInfo?.normalizedAuthMode {
        case "invite_only":
            return "Local accounts are disabled on this server. Redeem an invite code to sign in."
        case "passphrase":
            return "Local accounts are disabled on this server. Enter the server passphrase to sign in."
        default:
            return "Local accounts are disabled on this server. Use an invite code or server passphrase instead."
        }
    }

    private static func nonEmptyTrimmed(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Cross-platform capability-gated Account Sign-In, Registration, Invite Code, and Server Passphrase sheet.
public struct AccountAuthSheet: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedMode: MumboAccountAuthMode
    @State private var usernameInput: String = ""
    @State private var passwordInput: String = ""
    @State private var displayNameInput: String = ""
    @State private var inviteCodeInput: String = ""
    @State private var passphraseInput: String = ""
    @State private var rememberPasswordInput: Bool = false
    @State private var isSubmitting: Bool = false
    @State private var localError: String?

    public init(store: MumboSessionStore, initialMode: MumboAccountAuthMode? = nil) {
        self.store = store
        let modes = AccountAuthSheetLogic.availableModes(for: store.serverInfo)
        let resolved: MumboAccountAuthMode
        if let initialMode, modes.contains(initialMode) {
            resolved = initialMode
        } else {
            resolved = AccountAuthSheetLogic.defaultMode(for: store.serverInfo)
        }
        _selectedMode = State(initialValue: resolved)
    }

    private var availableModes: [MumboAccountAuthMode] {
        AccountAuthSheetLogic.availableModes(for: store.serverInfo)
    }

    private var localAccountsDisabled: Bool {
        store.serverInfo?.areLocalAccountsExplicitlyDisabled == true
    }

    private var usernameValidationError: String? {
        guard selectedMode == .localRegister, !usernameInput.isEmpty else { return nil }
        return MumboAccountAuthValidation.validateUsername(usernameInput)
    }

    private var passwordValidationError: String? {
        guard selectedMode == .localRegister, !passwordInput.isEmpty else { return nil }
        return MumboAccountAuthValidation.validateRegistrationPassword(passwordInput)
    }

    private var canSubmit: Bool {
        AccountAuthSheetLogic.canSubmit(
            mode: selectedMode,
            serverInfo: store.serverInfo,
            username: usernameInput,
            password: passwordInput,
            inviteCode: inviteCodeInput,
            passphrase: passphraseInput
        )
    }

    public var body: some View {
        NavigationStack {
            Form {
                if localAccountsDisabled {
                    Section {
                        Label(
                            l10n(AccountAuthSheetLogic.localAccountsDisabledNotice(for: store.serverInfo)),
                            systemImage: "info.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                if availableModes.count > 1 {
                    Section {
                        Picker(l10n("Method"), selection: $selectedMode) {
                            ForEach(availableModes) { mode in
                                Text(l10n(mode.displayTitle)).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel(l10n("Authentication Method"))
                    }
                }

                if let localError {
                    Section {
                        Label(localError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityLabel(localError)
                    }
                }

                modeFieldsSection
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 440, minHeight: 360)
            #endif
            .navigationTitle(l10n("Account"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(l10n("Cancel")) {
                        clearSecrets()
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        submit()
                    } label: {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(l10n(submitButtonTitle))
                        }
                    }
                    .disabled(isSubmitting || !canSubmit || !store.isConnectedToServer)
                    .accessibilityLabel(l10n(submitButtonTitle))
                }
            }
            .onChange(of: selectedMode) { _, _ in
                localError = nil
                rememberPasswordInput = false
                clearSecrets()
            }
            .onAppear {
                if !availableModes.contains(selectedMode) {
                    selectedMode = AccountAuthSheetLogic.defaultMode(for: store.serverInfo)
                }
            }
            .onDisappear {
                clearSecrets()
            }
        }
    }

    @ViewBuilder
    private var modeFieldsSection: some View {
        switch selectedMode {
        case .localLogin:
            Section {
                TextField(l10n("Username"), text: $usernameInput)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .textContentType(.username)
                    #endif
                    .accessibilityLabel(l10n("Username"))
                SecureField(l10n("Password"), text: $passwordInput)
                    #if os(iOS)
                    .textContentType(.password)
                    #endif
                    .accessibilityLabel(l10n("Password"))
                TextField(l10n("Display Name (Optional)"), text: $displayNameInput)
                    .accessibilityLabel(l10n("Display Name (Optional)"))
                Toggle(l10n("Remember account & password"), isOn: $rememberPasswordInput)
                    .accessibilityLabel(l10n("Remember account & password"))
            } header: {
                Text(l10n("Local Account"))
            } footer: {
                Text(l10n("Credentials are exchanged for a device session stored in Keychain."))
                    .font(.caption2)
            }

        case .localRegister:
            Section {
                TextField(l10n("Username"), text: $usernameInput)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .textContentType(.username)
                    #endif
                    .accessibilityLabel(l10n("Username"))
                if let usernameValidationError {
                    Text(l10n(usernameValidationError))
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                SecureField(l10n("Password"), text: $passwordInput)
                    #if os(iOS)
                    .textContentType(.newPassword)
                    #endif
                    .accessibilityLabel(l10n("Password"))
                if let passwordValidationError {
                    Text(l10n(passwordValidationError))
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                TextField(l10n("Display Name (Optional)"), text: $displayNameInput)
                    .accessibilityLabel(l10n("Display Name (Optional)"))

                if AccountAuthSheetLogic.requiresInviteOnRegister(for: store.serverInfo) {
                    SecureField(l10n("Invite Code"), text: $inviteCodeInput)
                        .accessibilityLabel(l10n("Invite Code"))
                }
                if AccountAuthSheetLogic.requiresPassphraseOnRegister(for: store.serverInfo) {
                    SecureField(l10n("Server Passphrase"), text: $passphraseInput)
                        .accessibilityLabel(l10n("Server Passphrase"))
                }
            } header: {
                Text(l10n("Create Account"))
            } footer: {
                Text(l10n("Use 3–64 characters (a–z, 0–9, '_', '-', '.') and a password of 8–128 characters."))
                    .font(.caption2)
            }

        case .invite:
            Section {
                SecureField(l10n("Invite Code"), text: $inviteCodeInput)
                    .accessibilityLabel(l10n("Invite Code"))
                TextField(l10n("Display Name (Optional)"), text: $displayNameInput)
                    .accessibilityLabel(l10n("Display Name (Optional)"))
            } header: {
                Text(l10n("Invite Code"))
            } footer: {
                Text(l10n("Redeem a single-use or multi-use invite issued by the server administrator."))
                    .font(.caption2)
            }

        case .passphrase:
            Section {
                SecureField(l10n("Server Passphrase"), text: $passphraseInput)
                    .accessibilityLabel(l10n("Server Passphrase"))
                TextField(l10n("Display Name (Optional)"), text: $displayNameInput)
                    .accessibilityLabel(l10n("Display Name (Optional)"))
            } header: {
                Text(l10n("Server Passphrase"))
            } footer: {
                Text(l10n("Enter the shared passphrase configured by the server administrator."))
                    .font(.caption2)
            }
        }
    }

    private var submitButtonTitle: String {
        switch selectedMode {
        case .localLogin: return "Sign In"
        case .localRegister: return "Create Account"
        case .invite: return "Redeem Invite"
        case .passphrase: return "Continue"
        }
    }

    private func clearSecrets() {
        passwordInput = ""
        passphraseInput = ""
        inviteCodeInput = ""
        rememberPasswordInput = false
    }

    private func submit() {
        localError = nil
        let request = AccountAuthSheetLogic.makeRequest(
            mode: selectedMode,
            serverInfo: store.serverInfo,
            username: usernameInput,
            password: passwordInput,
            displayName: displayNameInput,
            inviteCode: inviteCodeInput,
            passphrase: passphraseInput
        )
        let shouldRemember: Bool? = (selectedMode == .localLogin) ? rememberPasswordInput : nil
        clearSecrets()
        rememberPasswordInput = false
        isSubmitting = true
        Task {
            do {
                _ = try await store.authenticateSession(request: request, rememberPassword: shouldRemember)
                isSubmitting = false
                InteractionFeedback.action()
                dismiss()
            } catch {
                isSubmitting = false
                localError = l10n(MumboAccountAuthErrorMapper.userMessage(for: error))
            }
        }
    }

    private func l10n(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }
}
