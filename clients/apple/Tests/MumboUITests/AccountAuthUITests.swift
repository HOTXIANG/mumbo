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
    }
}
