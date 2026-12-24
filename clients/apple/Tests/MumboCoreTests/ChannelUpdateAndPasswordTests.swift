import Foundation
import XCTest
@testable import MumboCore

private final class ChannelPatchMockURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class ChannelUpdateAndPasswordTests: XCTestCase {
    func testChannelDecodesLegacyJSONWithDefaults() throws {
        let legacyJSON = """
        {
            "id": "root",
            "parent_id": null,
            "name": "Root",
            "description": "Default",
            "position": 0,
            "max_users": 0,
            "room_name": "mumbo-root",
            "created_at": "2026-12-24T12:00:00Z"
        }
        """.data(using: .utf8)!

        let channel = try JSONDecoder().decode(MumboChannel.self, from: legacyJSON)
        XCTAssertFalse(channel.isPasswordProtected)
        XCTAssertFalse(channel.isTemporary)
    }

    func testUpdateChannelSendsPatchWithTriStatePassword() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChannelPatchMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = MumboAPIClient(baseURL: URL(string: "http://127.0.0.1:8080")!, session: session)

        ChannelPatchMockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "PATCH")
            XCTAssertEqual(request.url?.path, "/api/v1/channels/vault-1")
            let bodyData: Data
            if let httpBody = request.httpBody {
                bodyData = httpBody
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                bodyData = data
            } else {
                bodyData = Data()
            }
            let obj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            XCTAssertEqual(obj?["description"] as? String, "Updated")
            XCTAssertEqual(obj?["temporary"] as? Bool, true)
            XCTAssertEqual(obj?["clear_password"] as? Bool, true)
            XCTAssertNil(obj?["password"])

            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            let payload = """
            {
                "id": "vault-1",
                "parent_id": "root",
                "name": "Vault",
                "description": "Updated",
                "position": 1,
                "max_users": 0,
                "temporary": true,
                "has_password": false,
                "room_name": "mumbo-vault-1",
                "created_at": "2026-12-24T12:00:00Z"
            }
            """.data(using: .utf8)!
            return (resp, payload)
        }
        defer { ChannelPatchMockURLProtocol.handler = nil }

        let updated = try await client.updateChannel(
            id: "vault-1",
            request: UpdateChannelRequest(
                description: "Updated",
                temporary: true,
                clearPassword: true
            )
        )
        XCTAssertEqual(updated.description, "Updated")
        XCTAssertTrue(updated.isTemporary)
        XCTAssertFalse(updated.isPasswordProtected)
    }

    func testCreateAndJoinTokenRequestsEncodePassword() throws {
        let create = CreateChannelRequest(
            name: "Vault",
            temporary: true,
            password: "init-secret"
        )
        let createObj = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(create)
        ) as? [String: Any]
        XCTAssertEqual(createObj?["temporary"] as? Bool, true)
        XCTAssertEqual(createObj?["password"] as? String, "init-secret")

        let token = JoinTokenRequest(identity: "alice", password: "init-secret")
        let tokenObj = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(token)
        ) as? [String: Any]
        XCTAssertEqual(tokenObj?["password"] as? String, "init-secret")
    }
}
