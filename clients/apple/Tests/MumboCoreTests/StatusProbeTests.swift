import Foundation
import XCTest
@testable import MumboCore

private final class StatusStubURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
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

final class StatusProbeTests: XCTestCase {
    override func tearDown() {
        StatusStubURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StatusStubURLProtocol.self]
        return MumboAPIClient(
            baseURL: URL(string: "https://mumbo.example.com")!,
            session: URLSession(configuration: config)
        )
    }

    func testDecodePublicStatusWithAndWithoutActiveUsers() throws {
        let fullJSON = """
        {
          "status": "ok",
          "version": "0.1.0",
          "channel_count": 4,
          "active_users": 10,
          "max_users": 10,
          "allow_anonymous": true,
          "server_time": "2026-12-24T19:30:00Z"
        }
        """.data(using: .utf8)!
        let full = try JSONDecoder().decode(MumboPublicStatus.self, from: fullJSON)
        XCTAssertEqual(full.status, "ok")
        XCTAssertEqual(full.channelCount, 4)
        XCTAssertEqual(full.activeUsers, 10)
        XCTAssertEqual(full.maxUsers, 10)
        XCTAssertTrue(full.isFull)
        XCTAssertTrue(full.allowAnonymous)

        let hiddenJSON = """
        {
          "status": "ok",
          "version": "0.1.0",
          "channel_count": 2,
          "max_users": 0,
          "allow_anonymous": false,
          "server_time": "2026-12-24T19:30:00Z"
        }
        """.data(using: .utf8)!
        let hidden = try JSONDecoder().decode(MumboPublicStatus.self, from: hiddenJSON)
        XCTAssertNil(hidden.activeUsers)
        XCTAssertEqual(hidden.maxUsers, 0)
        XCTAssertFalse(hidden.isFull)
        XCTAssertFalse(hidden.allowAnonymous)

        let noCountsJSON = """
        {
          "status": "ok",
          "version": "0.1.0",
          "channel_count": 2,
          "allow_anonymous": true,
          "server_time": "2026-12-24T19:30:00Z"
        }
        """.data(using: .utf8)!
        let noCounts = try JSONDecoder().decode(MumboPublicStatus.self, from: noCountsJSON)
        XCTAssertNil(noCounts.activeUsers)
        XCTAssertNil(noCounts.maxUsers)
        XCTAssertFalse(noCounts.isFull)
        XCTAssertTrue(noCounts.allowAnonymous)
    }

    func testLatencyTierThresholdsMatchDesignTokens() {
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 0), .good)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 125), .good)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 126), .fair)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 250), .fair)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 251), .poor)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: nil), .unreachable)
    }

    func testProbeStatusRequestsUncachedStatusEndpoint() async throws {
        var capturedRequest: URLRequest?
        StatusStubURLProtocol.handler = { req in
            capturedRequest = req
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            let body = """
            {
              "status": "ok",
              "version": "0.1.0",
              "channel_count": 3,
              "active_users": 2,
              "max_users": 20,
              "allow_anonymous": true,
              "server_time": "2026-12-24T19:30:00Z"
            }
            """.data(using: .utf8)!
            return (resp, body)
        }

        let result = try await makeClient().probeStatus()
        XCTAssertEqual(capturedRequest?.url?.path, "/api/v1/status")
        XCTAssertEqual(capturedRequest?.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(result.status.channelCount, 3)
        XCTAssertEqual(result.status.activeUsers, 2)
        XCTAssertEqual(result.status.maxUsers, 20)
        XCTAssertGreaterThanOrEqual(result.rttMs, 0)
    }
}
