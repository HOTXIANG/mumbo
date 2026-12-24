import Foundation

/// A Sendable JSON value used by Mumbo's zero-dependency MCP protocol layer.
public enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            // Decode Bool before Int/Double to avoid NSNumber bridging ambiguity.
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case let .int(value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    public static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public func prettyJSONString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}

public enum MCPConstants {
    public static let protocolVersion = "2025-03-26"
    public static let jsonRPCVersion = "2.0"

    public static let parseErrorCode = -32700
    public static let invalidRequestCode = -32600
    public static let methodNotFoundCode = -32601
    public static let invalidParamsCode = -32602
    public static let internalErrorCode = -32603
}

public struct MCPRequest: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let id: JSONValue?
    public let method: String
    public let params: [String: JSONValue]?

    public init(
        jsonrpc: String = MCPConstants.jsonRPCVersion,
        id: JSONValue? = nil,
        method: String,
        params: [String: JSONValue]? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct MCPError: Codable, Equatable, Sendable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct MCPResponse: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let id: JSONValue
    public let result: JSONValue?
    public let error: MCPError?

    public init(
        id: JSONValue,
        result: JSONValue? = nil,
        error: MCPError? = nil
    ) {
        self.jsonrpc = MCPConstants.jsonRPCVersion
        self.id = id
        self.result = result
        self.error = error
    }
}

public struct MCPTool: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct MCPResource: Codable, Equatable, Sendable {
    public let uri: String
    public let name: String
    public let mimeType: String
    public let description: String?

    public init(uri: String, name: String, mimeType: String = "application/json", description: String? = nil) {
        self.uri = uri
        self.name = name
        self.mimeType = mimeType
        self.description = description
    }
}

public struct MCPPromptArgument: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let required: Bool

    public init(name: String, description: String, required: Bool = false) {
        self.name = name
        self.description = description
        self.required = required
    }
}

public struct MCPPrompt: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let arguments: [MCPPromptArgument]

    public init(name: String, description: String, arguments: [MCPPromptArgument] = []) {
        self.name = name
        self.description = description
        self.arguments = arguments
    }
}

public struct MCPContentBlock: Codable, Equatable, Sendable {
    public let type: String
    public let text: String

    public init(type: String = "text", text: String) {
        self.type = type
        self.text = text
    }
}

public struct MCPToolResult: Codable, Equatable, Sendable {
    public let content: [MCPContentBlock]
    public let structuredContent: JSONValue?
    public let isError: Bool?

    public init(
        content: [MCPContentBlock],
        structuredContent: JSONValue? = nil,
        isError: Bool? = nil
    ) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }

    public static func json(_ value: JSONValue) -> MCPToolResult {
        MCPToolResult(
            content: [MCPContentBlock(text: value.prettyJSONString())],
            structuredContent: value,
            isError: nil
        )
    }

    public static func error(_ message: String) -> MCPToolResult {
        MCPToolResult(
            content: [MCPContentBlock(text: message)],
            structuredContent: nil,
            isError: true
        )
    }
}
