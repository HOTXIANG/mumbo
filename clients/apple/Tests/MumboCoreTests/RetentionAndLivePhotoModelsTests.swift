import Foundation
import XCTest
@testable import MumboCore

private final class RetentionMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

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

final class RetentionAndLivePhotoModelsTests: XCTestCase {
    private func makeClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RetentionMockURLProtocol.self]
        let session = URLSession(configuration: config)
        return MumboAPIClient(baseURL: URL(string: "http://127.0.0.1:8080")!, session: session)
    }

    override func tearDown() {
        RetentionMockURLProtocol.handler = nil
        super.tearDown()
    }

    func testDecodeServerInfoWithAndWithoutRetentionPolicy() throws {
        let withPolicyJSON = """
        {
          "name": "Mumbo Test",
          "version": "0.1.0",
          "protocol_version": "1",
          "root_channel_id": "root",
          "channel_count": 3,
          "retention_policy": {
            "message_retention_seconds": 2592000,
            "attachment_retention_seconds": 604800,
            "max_retention_seconds": 7776000
          }
        }
        """.data(using: .utf8)!

        let infoWithPolicy = try JSONDecoder().decode(MumboServerInfo.self, from: withPolicyJSON)
        XCTAssertEqual(infoWithPolicy.retentionPolicy?.messageRetentionSeconds, 2_592_000)
        XCTAssertEqual(infoWithPolicy.retentionPolicy?.attachmentRetentionSeconds, 604_800)
        XCTAssertEqual(infoWithPolicy.retentionPolicy?.maxRetentionSeconds, 7_776_000)
        XCTAssertEqual(infoWithPolicy.retentionPolicy?.attachmentRetentionDays, 7)

        let legacyJSON = """
        {
          "name": "Mumbo Legacy",
          "version": "0.1.0",
          "protocol_version": "1",
          "root_channel_id": "root",
          "channel_count": 1
        }
        """.data(using: .utf8)!

        let legacyInfo = try JSONDecoder().decode(MumboServerInfo.self, from: legacyJSON)
        XCTAssertNil(legacyInfo.retentionPolicy)
    }

    func testDecodeAttachmentWithHDRAndLivePhotoFieldsAndLegacyFallback() throws {
        let fullJSON = """
        {
          "id": "att_0123456789abcdef0123456789abcdef",
          "mime_type": "image/jpeg",
          "width": 1600,
          "height": 1200,
          "size_bytes": 420000,
          "url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef",
          "thumb_url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=thumb",
          "encrypted": false,
          "is_hdr": true,
          "hdr_format": "gain_map_jpeg",
          "media_kind": "live_photo",
          "live_video_mime_type": "video/quicktime",
          "live_video_size_bytes": 1850000,
          "live_video_etag": "\\"sha256-live\\"",
          "live_video_duration_ms": 2450,
          "live_video_url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=live_video",
          "created_at": "2026-12-26T00:00:00Z",
          "expires_at": "2027-01-02T00:00:00Z"
        }
        """.data(using: .utf8)!

        let att = try JSONDecoder().decode(MumboAttachment.self, from: fullJSON)
        XCTAssertTrue(att.isHDREnabled)
        XCTAssertEqual(att.hdrFormat, "gain_map_jpeg")
        XCTAssertTrue(att.isLivePhoto)
        XCTAssertEqual(att.mediaKind, "live_photo")
        XCTAssertEqual(att.liveVideoMIMEType, "video/quicktime")
        XCTAssertEqual(att.liveVideoSizeBytes, 1_850_000)
        XCTAssertEqual(att.liveVideoETag, "\"sha256-live\"")
        XCTAssertEqual(att.liveVideoDurationMs, 2_450)
        XCTAssertEqual(att.liveVideoURL, "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=live_video")
        XCTAssertEqual(att.expiresAt, "2027-01-02T00:00:00Z")
        XCTAssertFalse(att.isEncryptedBlob)

        let minimalJSON = """
        {
          "id": "att_fedcba9876543210fedcba9876543210",
          "mime_type": "image/png",
          "width": 640,
          "height": 480,
          "size_bytes": 12345,
          "url": "/api/v1/attachments/att_fedcba9876543210fedcba9876543210",
          "thumb_url": "/api/v1/attachments/att_fedcba9876543210fedcba9876543210?variant=thumb",
          "created_at": "2026-12-26T00:00:00Z"
        }
        """.data(using: .utf8)!

        let minimal = try JSONDecoder().decode(MumboAttachment.self, from: minimalJSON)
        XCTAssertFalse(minimal.isHDREnabled)
        XCTAssertNil(minimal.hdrFormat)
        XCTAssertFalse(minimal.isLivePhoto)
        XCTAssertNil(minimal.liveVideoURL)
        XCTAssertNil(minimal.expiresAt)
        XCTAssertEqual(MumboAttachmentVariant.liveVideo.rawValue, "live_video")
        XCTAssertEqual(MumboAttachmentUploadLimits.maxLiveVideoDurationMs, 6_000)
        XCTAssertEqual(MumboAttachmentUploadLimits.maxLiveVideoBytes, 15 * 1024 * 1024)
    }

    func testDownloadAttachmentLiveVideoUsesVariantAndRangeHeader() async throws {
        let client = makeClient()
        let token = "secret-join-jwt-token-value"
        let id = "att_0123456789abcdef0123456789abcdef"

        RetentionMockURLProtocol.handler = { req in
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertEqual(req.url?.query, "variant=live_video")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Range"), "bytes=0-15")
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "video/quicktime",
                    "ETag": "\"v1\""
                ]
            )!
            return (resp, Data([0x00, 0x01, 0x02, 0x03]))
        }

        let result = try await client.downloadAttachment(
            id: id,
            variant: .liveVideo,
            bearerToken: token,
            range: "bytes=0-15"
        )
        guard case let .data(data, mimeType, eTag) = result else {
            return XCTFail("Expected .data result")
        }
        XCTAssertEqual(data.count, 4)
        XCTAssertEqual(mimeType, "video/quicktime")
        XCTAssertEqual(eTag, "\"v1\"")
    }

    func testUploadLivePhotoVideoSendsPUTAndRedactsBearerTokenOnError() async throws {
        let client = makeClient()
        let secretToken = "eyJhbGciOiJIUzI1NiJ9.SUPERSECRETJWT.sig"
        let id = "att_0123456789abcdef0123456789abcdef"

        RetentionMockURLProtocol.handler = { req in
            XCTAssertEqual(req.httpMethod, "PUT")
            XCTAssertEqual(req.url?.path, "/api/v1/attachments/\(id)/live-video")
            XCTAssertEqual(req.url?.query, "encrypted=true")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(secretToken)")
            let errBody = """
            {"error":{"code":"attachment_expired","message":"expired token echo \(secretToken)"}}
            """.data(using: .utf8)!
            let resp = HTTPURLResponse(url: req.url!, statusCode: 410, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, errBody)
        }

        do {
            _ = try await client.uploadLivePhotoVideo(
                attachmentID: id,
                data: Data("cipher".utf8),
                mimeType: "application/octet-stream",
                encrypted: true,
                bearerToken: secretToken
            )
            XCTFail("Expected 410 error")
        } catch let error as MumboAPIError {
            XCTAssertTrue(error.isAttachmentExpired)
            XCTAssertFalse(error.localizedDescription.contains(secretToken))
            XCTAssertTrue(error.localizedDescription.contains("[redacted]"))
        }
    }

    func testIsAttachmentExpiredPredicate() {
        XCTAssertTrue(MumboAPIError.httpError(statusCode: 410, code: "attachment_expired", message: "gone").isAttachmentExpired)
        XCTAssertTrue(MumboAPIError.httpError(statusCode: 410, code: "gone", message: "gone").isAttachmentExpired)
        XCTAssertFalse(MumboAPIError.httpError(statusCode: 404, code: "attachment_not_found", message: "missing").isAttachmentExpired)
        XCTAssertFalse(MumboAPIError.httpError(statusCode: 500, code: "internal_error", message: "err").isAttachmentExpired)
        XCTAssertFalse(MumboAPIError.httpError(statusCode: 409, code: "e2ee_attachment_plaintext_forbidden", message: "no").isAttachmentExpired)
    }

    func testAttachmentCacheRemoveAllVariantsRespectsScope() {
        let cache = MumboAttachmentCache()
        let id = "att_0123456789abcdef0123456789abcdef"
        cache.set(id: id, variant: .thumb, data: Data([1, 2]), mimeType: "image/jpeg", serverKey: "s1", identity: "alice")
        cache.set(id: id, variant: .original, data: Data([3, 4]), mimeType: "image/jpeg", serverKey: "s1", identity: "alice")
        cache.set(id: id, variant: .liveVideo, data: Data([5, 6]), mimeType: "video/quicktime", serverKey: "s1", identity: "alice")
        cache.set(id: id, variant: .thumb, data: Data([7, 8]), mimeType: "image/jpeg", serverKey: "s1", identity: "bob")

        cache.removeAllVariants(id: id, serverKey: "s1", identity: "alice")

        XCTAssertNil(cache.get(id: id, variant: .thumb, serverKey: "s1", identity: "alice"))
        XCTAssertNil(cache.get(id: id, variant: .original, serverKey: "s1", identity: "alice"))
        XCTAssertNil(cache.get(id: id, variant: .liveVideo, serverKey: "s1", identity: "alice"))
        XCTAssertNotNil(cache.get(id: id, variant: .thumb, serverKey: "s1", identity: "bob"))
    }
}
