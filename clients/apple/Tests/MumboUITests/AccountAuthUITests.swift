import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest

final class AccountAuthUITests: XCTestCase {
    private func makeInfo(
        authMode: String? = "optional",
        allowLocalAccounts: Bool? = true,
        guestDirectMessages: Bool? = true,
        adminAPIAvailable: Bool? = true
    ) -> MumboServerInfo {
        MumboServerInfo(
            name: "Test",
            version: "1.0.0",
            protocolVersion: "1",
            rootChannelID: "root",
            channelCount: 1,
            authMode: authMode,
            allowLocalAccounts: allowLocalAccounts,
            guestDirectMessages: guestDirectMessages,
            adminAPIAvailable: adminAPIAvailable
        )
    }

    func testAvailableAndDefaultModesFollowServerCapabilities() {
        XCTAssertEqual(
            AccountAuthSheetLogic.availableModes(for: makeInfo(authMode: "optional", allowLocalAccounts: true)),
            [.localLogin, .localRegister, .invite, .passphrase]
        )
        XCTAssertEqual(
            AccountAuthSheetLogic.defaultMode(for: makeInfo(authMode: "optional", allowLocalAccounts: true)),
            .localLogin
        )
        XCTAssertEqual(
            AccountAuthSheetLogic.defaultMode(for: makeInfo(authMode: "invite_only", allowLocalAccounts: true)),
            .invite
        )
        XCTAssertEqual(
            AccountAuthSheetLogic.defaultMode(for: makeInfo(authMode: "passphrase", allowLocalAccounts: true)),
            .passphrase
        )
        XCTAssertEqual(
            AccountAuthSheetLogic.availableModes(for: makeInfo(authMode: "invite_only", allowLocalAccounts: false)),
            [.invite, .passphrase]
        )
        XCTAssertEqual(
            AccountAuthSheetLogic.availableModes(for: makeInfo(authMode: "passphrase", allowLocalAccounts: false)),
            [.passphrase, .invite]
        )
        // Legacy server with nil capabilities stays compatible.
        XCTAssertEqual(
            AccountAuthSheetLogic.availableModes(for: makeInfo(authMode: nil, allowLocalAccounts: nil)),
            [.localLogin, .localRegister, .invite, .passphrase]
        )
    }

    func testCanSubmitAndRequestBuilderEnforceOnboardingGates() {
        let inviteInfo = makeInfo(authMode: "invite_only", allowLocalAccounts: true)
        XCTAssertFalse(
            AccountAuthSheetLogic.canSubmit(
                mode: .localRegister,
                serverInfo: inviteInfo,
                username: "alice_1",
                password: "password123",
                inviteCode: "",
                passphrase: ""
            )
        )
        XCTAssertTrue(
            AccountAuthSheetLogic.canSubmit(
                mode: .localRegister,
                serverInfo: inviteInfo,
                username: "alice_1",
                password: "password123",
                inviteCode: "mbi_code",
                passphrase: ""
            )
        )
        let req = AccountAuthSheetLogic.makeRequest(
            mode: .localRegister,
            serverInfo: inviteInfo,
            username: "  Alice_1 ",
            password: "password123",
            displayName: "  Alice ",
            inviteCode: " mbi_code ",
            passphrase: "should-not-be-sent"
        )
        XCTAssertEqual(req.mode, "local_register")
        XCTAssertEqual(req.username, "alice_1")
        XCTAssertEqual(req.displayName, "Alice")
        XCTAssertEqual(req.inviteCode, "mbi_code")
        XCTAssertNil(req.passphrase)

        let disabledInfo = makeInfo(authMode: "passphrase", allowLocalAccounts: false)
        XCTAssertFalse(
            AccountAuthSheetLogic.canSubmit(
                mode: .localLogin,
                serverInfo: disabledInfo,
                username: "alice",
                password: "password123",
                inviteCode: "",
                passphrase: ""
            )
        )
        XCTAssertTrue(
            AccountAuthSheetLogic.canSubmit(
                mode: .passphrase,
                serverInfo: disabledInfo,
                username: "",
                password: "",
                inviteCode: "",
                passphrase: "secret"
            )
        )
    }

    @MainActor
    func testAuthViewsConstructCleanly() {
        let suite = "com.mumbo.tests.account-auth-ui.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults)
        )

        _ = AccountAuthSheet(store: store)
        _ = AdminAuthSheet(store: store)
        _ = MumboGuestDirectMessageBannerView(onSignIn: {})
        _ = ToastView(
            toast: MumboToast(
                type: .error,
                message: MumboAccountAuthCopy.directMessagesRequireAccount,
                actionLabel: "Sign In",
                action: .openAccountAuth
            ),
            onAction: { _ in }
        )
        _ = ServerBookmarkEditorView(
            bookmark: MumboServerBookmark(
                name: "Acct",
                baseURLString: "https://voice.example.com",
                identity: "alice",
                displayName: "Alice",
                authMode: .account,
                savedUsername: "alice",
                rememberPassword: true
            ),
            initiallyHasRememberedPassword: true,
            onSave: { _ in },
            onSaveAccountPassword: { _, _ in },
            onDeleteAccountPassword: { _ in }
        )
        _ = MumboDirectMessageHeaderView(
            peerIdentity: "usr_alice_42",
            displayName: "Alice",
            channelName: "Lobby",
            onBackToChannel: {}
        )
        _ = MumboDirectConversationRowView(
            conversation: MumboDirectConversation(
                peerIdentity: "usr_alice_42",
                peerDisplayName: "usr_alice_42",
                lastMessageID: "m1",
                lastMessageSeq: 1,
                lastMessagePreview: "hello",
                lastMessageSenderIdentity: "usr_alice_42",
                lastMessageAt: "2026-12-28T00:00:00Z"
            ),
            resolvedDisplayNameOverride: "Alice",
            onSelect: {}
        )
    }

    func testSidebarFooterPolicyShowsLeaveServerForBothGuestAndSignedIn() {
        // Guest connected: both Sign In and Leave Server visible.
        XCTAssertTrue(MumboSidebarFooterPolicy.showsLeaveServerButton(isConnectedToServer: true))
        XCTAssertTrue(
            MumboSidebarFooterPolicy.showsSignInButton(
                isConnectedToServer: true,
                isSignedInToServerAccount: false,
                isCredentialStoreLocked: false
            )
        )
        // Signed-in connected: Leave Server still visible, Sign In hidden.
        XCTAssertTrue(MumboSidebarFooterPolicy.showsLeaveServerButton(isConnectedToServer: true))
        XCTAssertFalse(
            MumboSidebarFooterPolicy.showsSignInButton(
                isConnectedToServer: true,
                isSignedInToServerAccount: true,
                isCredentialStoreLocked: false
            )
        )
        // Keychain locked while connected: Leave Server still visible, Sign In hidden.
        XCTAssertTrue(MumboSidebarFooterPolicy.showsLeaveServerButton(isConnectedToServer: true))
        XCTAssertFalse(
            MumboSidebarFooterPolicy.showsSignInButton(
                isConnectedToServer: true,
                isSignedInToServerAccount: false,
                isCredentialStoreLocked: true
            )
        )
        // Disconnected: neither visible.
        XCTAssertFalse(MumboSidebarFooterPolicy.showsLeaveServerButton(isConnectedToServer: false))
        XCTAssertFalse(
            MumboSidebarFooterPolicy.showsSignInButton(
                isConnectedToServer: false,
                isSignedInToServerAccount: false,
                isCredentialStoreLocked: false
            )
        )
    }

    func testDirectMessageDisplayLogicSuppressesUsrHandle() {
        XCTAssertNil(MumboDirectMessageDisplayLogic.formattedHandle(for: "usr_alice_42"))
        XCTAssertEqual(MumboDirectMessageDisplayLogic.formattedHandle(for: "guest-alice"), "guest-alice")
        XCTAssertEqual(MumboDirectMessageDisplayLogic.formattedHandle(for: "usr_alice_42", username: "@alice"), "alice")
        XCTAssertEqual(
            MumboDirectMessageDisplayLogic.resolvedDisplayTitle(
                peerIdentity: "usr_alice_42",
                peerDisplayName: "usr_alice_42"
            ),
            "Member"
        )
        XCTAssertEqual(
            MumboDirectMessageDisplayLogic.resolvedDisplayTitle(
                peerIdentity: "usr_alice_42",
                peerDisplayName: "usr_alice_42",
                knownDisplayName: "Alice"
            ),
            "Alice"
        )
    }

    @MainActor
    func testWelcomeHubStateQuickConnectAccountModeAndSecretClearing() {
        let suite = "com.mumbo.tests.welcome-account.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults)
        )
        let state = WelcomeHubState()
        state.quickURLString = "https://voice.example.com"
        state.quickAuthMode = .account
        state.quickIdentity = "  Alice  "
        state.quickDisplayName = ""
        state.quickPassword = "ephemeral_password"
        state.quickRememberPassword = true

        let bookmark = state.makeQuickBookmark()
        XCTAssertEqual(bookmark.authMode, .account)
        XCTAssertEqual(bookmark.savedUsername, "alice")
        XCTAssertEqual(bookmark.identity, "alice")
        XCTAssertEqual(bookmark.displayName, "alice")
        XCTAssertTrue(bookmark.rememberPassword)

        let consumed = state.consumeQuickPassword()
        XCTAssertEqual(consumed, "ephemeral_password")
        XCTAssertEqual(state.quickPassword, "")

        // Clicking an account bookmark with no stored session or password opens the password prompt sheet.
        state.connectToBookmark(bookmark, using: store)
        XCTAssertEqual(state.accountConnectPromptBookmark?.id, bookmark.id)
        state.clearAccountPromptSecrets()
        XCTAssertEqual(state.accountConnectPromptPassword, "")
        XCTAssertFalse(state.accountConnectPromptRemember)
    }
}
