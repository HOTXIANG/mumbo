#if canImport(Network)
import Foundation
import Network

/// Loopback-only Streamable HTTP MCP bridge for Apple clients using `Network.framework`.
/// Serves `POST /mcp` and `DELETE /mcp` strictly on `127.0.0.1` for AI-agent debugging.
public final class MumboClientMCPHTTPBridge: @unchecked Sendable {
    private static let maxBodyBytes = 1024 * 1024
    private static let maxHeaderBytes = 64 * 1024

    private let server: MumboClientMCPServer
    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "org.mumbo.apple.mcp.bridge")
    private var listener: NWListener?

    public init(server: MumboClientMCPServer, port: UInt16 = 0) {
        self.server = server
        self.requestedPort = port
    }

    /// Starts listening on `127.0.0.1:<port>` and returns the actual bound port.
    public func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        let nwPort: NWEndpoint.Port = requestedPort == 0 ? .any : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener = try NWListener(using: parameters)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        return try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeGate()
            listener.stateUpdateHandler = { state in
                guard gate.tryAcquire() else { return }
                switch state {
                case .ready:
                    let actualPort = listener.port?.rawValue ?? 0
                    continuation.resume(returning: actualPort)
                case let .failed(error):
                    continuation.resume(throwing: error)
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                default:
                    gate.reset()
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var data = buffer
            if let chunk {
                data.append(chunk)
            }

            let separator = Data("\r\n\r\n".utf8)
            if let headerRange = data.range(of: separator) {
                let headerData = data.subdata(in: 0..<headerRange.lowerBound)
                guard headerData.count <= Self.maxHeaderBytes,
                      let headerText = String(data: headerData, encoding: .utf8)
                else {
                    self.sendResponse(
                        on: connection,
                        status: 400,
                        reason: "Bad Request",
                        contentType: "application/json; charset=utf-8",
                        body: Data(#"{"error":{"code":"bad_request","message":"malformed headers"}}"#.utf8)
                    )
                    return
                }

                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    connection.cancel()
                    return
                }
                let parts = requestLine.split(separator: " ").map(String.init)
                guard parts.count >= 2 else {
                    connection.cancel()
                    return
                }
                let method = parts[0]
                let path = parts[1].split(separator: "?").first.map(String.init) ?? parts[1]

                var contentLength = 0
                var origin: String?
                var sessionID: String?
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    switch key {
                    case "content-length":
                        contentLength = Int(val) ?? -1
                    case "origin" where !val.isEmpty:
                        origin = val
                    case "mcp-session-id" where !val.isEmpty:
                        sessionID = val
                    default:
                        break
                    }
                }

                if contentLength < 0 || contentLength > Self.maxBodyBytes {
                    self.sendResponse(
                        on: connection,
                        status: 400,
                        reason: "Bad Request",
                        contentType: "application/json; charset=utf-8",
                        body: Data(#"{"error":{"code":"invalid_length","message":"invalid Content-Length"}}"#.utf8)
                    )
                    return
                }

                let bodyStart = headerRange.upperBound
                let bodyCount = data.count - bodyStart
                if bodyCount < contentLength && !isComplete {
                    self.receiveHTTPRequest(on: connection, buffer: data)
                    return
                }

                let body = bodyCount > 0 ? data.subdata(in: bodyStart..<min(data.count, bodyStart + contentLength)) : Data()
                self.dispatchHTTP(
                    on: connection,
                    method: method,
                    path: path,
                    origin: origin,
                    sessionID: sessionID,
                    body: body
                )
                return
            }

            if data.count > Self.maxHeaderBytes || isComplete {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: data)
        }
    }

    private func dispatchHTTP(
        on connection: NWConnection,
        method: String,
        path: String,
        origin: String?,
        sessionID: String?,
        body: Data
    ) {
        if let origin, !Self.isAllowedOrigin(origin) {
            sendResponse(
                on: connection,
                status: 403,
                reason: "Forbidden",
                contentType: "application/json; charset=utf-8",
                body: Data(#"{"error":{"code":"forbidden_origin","message":"Origin header is not allowed"}}"#.utf8)
            )
            return
        }

        guard path == "/mcp" else {
            sendResponse(
                on: connection,
                status: 404,
                reason: "Not Found",
                contentType: "application/json; charset=utf-8",
                body: Data(#"{"error":{"code":"not_found","message":"use /mcp"}}"#.utf8)
            )
            return
        }

        switch method {
        case "DELETE":
            sendResponse(on: connection, status: 204, reason: "No Content", sessionID: sessionID)
        case "POST":
            let mcpServer = self.server
            let sid = sessionID ?? "mumbo-apple-mcp"
            Task { @MainActor in
                let reply = await mcpServer.handleJSON(body)
                if let reply {
                    self.sendResponse(
                        on: connection,
                        status: 200,
                        reason: "OK",
                        sessionID: sid,
                        contentType: "application/json; charset=utf-8",
                        body: reply
                    )
                } else {
                    self.sendResponse(
                        on: connection,
                        status: 202,
                        reason: "Accepted",
                        sessionID: sid
                    )
                }
            }
        default:
            sendResponse(
                on: connection,
                status: 405,
                reason: "Method Not Allowed",
                contentType: "application/json; charset=utf-8",
                body: Data(#"{"error":{"code":"method_not_allowed","message":"only POST and DELETE are supported"}}"#.utf8)
            )
        }
    }

    private func sendResponse(
        on connection: NWConnection,
        status: Int,
        reason: String,
        sessionID: String? = nil,
        contentType: String? = nil,
        body: Data = Data()
    ) {
        var header = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        if let contentType {
            header += "Content-Type: \(contentType)\r\n"
        }
        if let sessionID {
            header += "Mcp-Session-Id: \(sessionID)\r\n"
        }
        header += "\r\n"

        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func isAllowedOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased()
        else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}

private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        resumed = false
    }
}
#endif
