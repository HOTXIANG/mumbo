import Foundation
import MumboCore

@main
struct MumboAppleMCPCLI {
    static func main() async {
        var httpPort: UInt16?
        var serverURLString: String?
        var platform = "apple"

        var iterator = CommandLine.arguments.dropFirst().makeIterator()
        while let arg = iterator.next() {
            switch arg {
            case "--stdio":
                httpPort = nil
            case "--http":
                guard let value = iterator.next(), let port = UInt16(value) else {
                    writeStderr("error: --http requires a valid TCP port (0..65535)\n")
                    exit(2)
                }
                httpPort = port
            case "--server-url":
                guard let value = iterator.next(), !value.isEmpty else {
                    writeStderr("error: --server-url requires a URL\n")
                    exit(2)
                }
                serverURLString = value
            case "--platform":
                guard let value = iterator.next(), !value.isEmpty else {
                    writeStderr("error: --platform requires a value\n")
                    exit(2)
                }
                platform = value
            case "--help", "-h":
                writeStderr("Usage: MumboAppleMCP [--platform <name>] [--server-url <url>] [--stdio | --http <port>]\n")
                return
            default:
                writeStderr("error: unknown argument: \(arg)\n")
                exit(2)
            }
        }

        let apiClient: MumboAPIClient? = serverURLString.flatMap { URL(string: $0) }.map { MumboAPIClient(baseURL: $0) }
        let mcpServer = await MainActor.run {
            let transport = MockVoiceTransport()
            let controller = MumboSessionController(
                platform: platform,
                apiClient: apiClient,
                transport: transport
            )
            return MumboClientMCPServer(session: controller)
        }

        if let port = httpPort {
            #if canImport(Network)
            let bridge = MumboClientMCPHTTPBridge(server: mcpServer, port: port)
            do {
                let bound = try await bridge.start()
                writeStderr("MumboAppleMCP listening on http://127.0.0.1:\(bound)/mcp\n")
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                }
                bridge.stop()
            } catch {
                writeStderr("error: failed to start HTTP bridge: \(error)\n")
                exit(1)
            }
            #else
            writeStderr("error: Network.framework is unavailable on this platform\n")
            exit(1)
            #endif
            return
        }

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let input = trimmed.data(using: .utf8) else { continue }
            if let output = await mcpServer.handleJSON(input) {
                FileHandle.standardOutput.write(output)
                FileHandle.standardOutput.write(Data([0x0A]))
            }
        }
    }

    private static func writeStderr(_ message: String) {
        if let data = message.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
