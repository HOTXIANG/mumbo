import Foundation

public enum MumboAPIError: Error, Equatable, LocalizedError, Sendable {
    case invalidURL(String)
    case invalidResponse
    case httpError(statusCode: Int, code: String, message: String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(value):
            return "Invalid URL: \(value)"
        case .invalidResponse:
            return "Server returned a non-HTTP response."
        case let .httpError(statusCode, code, message):
            return "HTTP \(statusCode) (\(code)): \(message)"
        case let .decodingFailed(reason):
            return "Failed to decode response: \(reason)"
        }
    }
}

public struct MumboAPIClient: Sendable {
    public let baseURL: URL
    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
    }

    public func healthz() async throws -> HealthResponse {
        try await send(method: "GET", path: "healthz")
    }

    public func fetchServerInfo() async throws -> MumboServerInfo {
        try await send(method: "GET", path: "api/v1/server")
    }

    public func listChannels() async throws -> [MumboChannel] {
        let response: ChannelsResponse = try await send(method: "GET", path: "api/v1/channels")
        return response.channels
    }

    public func fetchPresence() async throws -> [PresenceParticipant] {
        let response: PresenceResponse = try await send(method: "GET", path: "api/v1/presence")
        return response.participants
    }

    public func createChannel(_ request: CreateChannelRequest) async throws -> MumboChannel {
        try await send(method: "POST", path: "api/v1/channels", body: request)
    }

    public func deleteChannel(id: String) async throws {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        _ = try await perform(method: "DELETE", path: "api/v1/channels/\(encodedID)")
    }

    public func requestJoinToken(
        channelID: String,
        request: JoinTokenRequest
    ) async throws -> JoinTokenResponse {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        return try await send(
            method: "POST",
            path: "api/v1/channels/\(encodedID)/token",
            body: request
        )
    }

    // MARK: - Private helpers

    private func makeURL(path: String) throws -> URL {
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullString = "\(trimmedBase)/\(trimmedPath)"
        guard let url = URL(string: fullString) else {
            throw MumboAPIError.invalidURL(fullString)
        }
        return url
    }

    private func send<Response: Decodable>(
        method: String,
        path: String
    ) async throws -> Response {
        let data = try await perform(method: method, path: path, bodyData: nil)
        return try decode(Response.self, from: data)
    }

    private func send<Body: Encodable, Response: Decodable>(
        method: String,
        path: String,
        body: Body
    ) async throws -> Response {
        let bodyData = try encoder.encode(body)
        let data = try await perform(method: method, path: path, bodyData: bodyData)
        return try decode(Response.self, from: data)
    }

    private func perform(
        method: String,
        path: String,
        bodyData: Data? = nil
    ) async throws -> Data {
        var request = URLRequest(url: try makeURL(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }

        guard (200..<300).contains(http.statusCode) else {
            if let envelope = try? decoder.decode(MumboAPIErrorEnvelope.self, from: data) {
                throw MumboAPIError.httpError(
                    statusCode: http.statusCode,
                    code: envelope.error.code,
                    message: envelope.error.message
                )
            }
            let fallback = String(data: data, encoding: .utf8) ?? "Unexpected HTTP error"
            throw MumboAPIError.httpError(
                statusCode: http.statusCode,
                code: "http_error",
                message: fallback
            )
        }

        return data
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw MumboAPIError.decodingFailed(error.localizedDescription)
        }
    }
}
