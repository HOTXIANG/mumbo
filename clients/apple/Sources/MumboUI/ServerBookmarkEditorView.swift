import MumboCore
import SwiftUI

/// Add / edit modal for Mumbo control-plane server bookmarks.
/// Passwords remain strictly ephemeral in `@State` and are never persisted on `MumboServerBookmark`.
public struct ServerBookmarkEditorView: View {
    public let existingBookmark: MumboServerBookmark?
    public let initiallyHasRememberedPassword: Bool
    public let onSave: (MumboServerBookmark) -> Void
    public let onSaveAccountPassword: ((_ password: String, _ bookmark: MumboServerBookmark) -> Void)?
    public let onDeleteAccountPassword: ((_ bookmark: MumboServerBookmark) -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var baseURLString: String
    @State private var authMode: MumboBookmarkAuthMode
    @State private var identity: String
    @State private var displayName: String
    @State private var passwordInput: String = ""
    @State private var rememberPassword: Bool

    public init(
        bookmark: MumboServerBookmark? = nil,
        initiallyHasRememberedPassword: Bool = false,
        onSave: @escaping (MumboServerBookmark) -> Void,
        onSaveAccountPassword: ((_ password: String, _ bookmark: MumboServerBookmark) -> Void)? = nil,
        onDeleteAccountPassword: ((_ bookmark: MumboServerBookmark) -> Void)? = nil
    ) {
        self.existingBookmark = bookmark
        self.initiallyHasRememberedPassword = initiallyHasRememberedPassword
        self.onSave = onSave
        self.onSaveAccountPassword = onSaveAccountPassword
        self.onDeleteAccountPassword = onDeleteAccountPassword
        let initialMode = bookmark?.authMode ?? .guest
        _name = State(initialValue: bookmark?.name ?? "")
        _baseURLString = State(initialValue: bookmark?.baseURLString ?? "http://127.0.0.1:8080")
        _authMode = State(initialValue: initialMode)
        _identity = State(initialValue: initialMode == .account ? (bookmark?.savedUsername ?? bookmark?.identity ?? "") : (bookmark?.identity ?? "mumbo-user"))
        _displayName = State(initialValue: bookmark?.displayName ?? "")
        _rememberPassword = State(initialValue: initialMode == .account ? (bookmark?.rememberPassword ?? false) : false)
    }

    private var canSave: Bool {
        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !trimmedIdentity.isEmpty,
              let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return false
        }
        return true
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name (e.g. Local Dev)", text: $name)
                    TextField("Control Plane URL", text: $baseURLString)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                }

                Section {
                    Picker("Mode", selection: $authMode) {
                        ForEach(MumboBookmarkAuthMode.allCases) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Connection Mode")
                    .onChange(of: authMode) { _, newMode in
                        if newMode == .guest {
                            passwordInput = ""
                            rememberPassword = false
                        }
                    }

                    if authMode == .account {
                        TextField("Username", text: $identity)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .textContentType(.username)
                            #endif
                            .autocorrectionDisabled()
                            .accessibilityLabel("Username")
                        SecureField(
                            initiallyHasRememberedPassword ? "Password (saved in Keychain)" : "Password",
                            text: $passwordInput
                        )
                        #if os(iOS)
                        .textContentType(.password)
                        #endif
                        .accessibilityLabel("Password")
                        TextField("Display Name (Optional)", text: $displayName)
                            .accessibilityLabel("Display Name (Optional)")
                        Toggle("Remember account & password", isOn: $rememberPassword)
                            .accessibilityLabel("Remember account & password")
                    } else {
                        TextField("Username / Identity", text: $identity)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        TextField("Display Name (Optional)", text: $displayName)
                    }
                } header: {
                    Text("Identity")
                } footer: {
                    if authMode == .account {
                        Text("Passwords are stored only in Keychain (This Device Only) when enabled and are never included in bookmarks or exports.")
                            .font(.caption2)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 420, minHeight: authMode == .account ? 360 : 300)
            #endif
            .navigationTitle(existingBookmark == nil ? "Add Server" : "Edit Server")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        passwordInput = ""
                        InteractionFeedback.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let fallbackName = URL(string: trimmedURL)?.host ?? "Mumbo Server"
                        let normalizedAccountUser = authMode == .account
                            ? MumboAccountAuthValidation.normalizedUsername(trimmedIdentity)
                            : nil
                        let resolvedIdentity = normalizedAccountUser ?? trimmedIdentity
                        let ephemeralPassword = passwordInput
                        passwordInput = ""

                        let bookmark = MumboServerBookmark(
                            id: existingBookmark?.id ?? UUID(),
                            name: trimmedName.isEmpty ? fallbackName : trimmedName,
                            baseURLString: trimmedURL,
                            identity: resolvedIdentity,
                            displayName: trimmedDisplay.isEmpty ? resolvedIdentity : trimmedDisplay,
                            authMode: authMode,
                            savedUsername: normalizedAccountUser,
                            rememberPassword: authMode == .account ? rememberPassword : false
                        )
                        InteractionFeedback.action()
                        onSave(bookmark)
                        if bookmark.authMode == .account && bookmark.rememberPassword {
                            if !ephemeralPassword.isEmpty {
                                onSaveAccountPassword?(ephemeralPassword, bookmark)
                            }
                        } else {
                            onDeleteAccountPassword?(bookmark)
                        }
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
            .onDisappear {
                passwordInput = ""
            }
        }
    }
}
