import Foundation
import XCTest
@testable import MumboCore

final class AuthTests: XCTestCase {
    func testDecodeAuthAndInviteDTOs() throws {
        let sessionJSON = """
        {
          "user": {
            "user_id": "usr_0123456789abcdef",
            "display_name": "Alice",
            "username": "alice",
            "provider": "local",
            "external_identities": [],
            "created_at": "2026-12-25T00:00:00Z",
            "updated_at": "2026-12-25T00:00:00Z",
            "last_seen_at": "2026-12-25T00:00:00Z"
          },
          "access_token": "mbs_example_token",
          "access_expires_at": "2026-12-25T00:15:00Z",
          "refresh_token": "mbr_example_token",
          "refresh_expires_at": "2027-01-24T00:00:00Z",
          "family_id": "fam_0123456789abcdef",
          "auth_method": "local_login"
        }
        """.data(using: .utf8)!

        let session = try JSONDecoder().decode(AuthSessionResponse.self, from: sessionJSON)
        XCTAssertEqual(session.user.userID, "usr_0123456789abcdef")
        XCTAssertEqual(session.user.provider, .local)
        XCTAssertEqual(session.familyID, "fam_0123456789abcdef")

        let inviteJSON = """
        {
          "invite": {
            "id": "inv_0123456789abcdef",
            "label": "VIP",
            "max_uses": 1,
            "uses": 0,
            "created_at": "2026-12-25T00:00:00Z",
            "expires_at": null,
            "updated_at": "2026-12-25T00:00:00Z",
            "version": 1,
            "active": true
          },
          "code": "mbi_example_code"
        }
        """.data(using: .utf8)!

        let created = try JSONDecoder().decode(AdminCreateInviteResponse.self, from: inviteJSON)
        XCTAssertEqual(created.invite.id, "inv_0123456789abcdef")
        XCTAssertEqual(created.invite.maxUses, 1)
        XCTAssertTrue(created.invite.active)
        XCTAssertEqual(created.code, "mbi_example_code")
    }
}
