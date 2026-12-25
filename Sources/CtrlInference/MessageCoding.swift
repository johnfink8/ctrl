import CtrlCore
import Foundation

// How the conversation is saved. Reading a message back has to give exactly the message that was saved: the model
// server reuses what it has already read only while the conversation is the same to the last character.

extension ContentPart: Codable {
    private enum CodingKeys: String, CodingKey { case text, jpeg }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if let jpeg = try fields.decodeIfPresent(Data.self, forKey: .jpeg) {
            self = .imageJPEG(jpeg)
        } else {
            self = .text(try fields.decode(String.self, forKey: .text))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text): try fields.encode(text, forKey: .text)
        case .imageJPEG(let jpeg): try fields.encode(jpeg, forKey: .jpeg)
        }
    }
}

extension ToolCall: Codable {
    private enum CodingKeys: String, CodingKey { case id, name, arguments, extra }

    /// `arguments` and `parseError` follow from the raw text.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = .parseCapturingError(
            id: try fields.decode(String.self, forKey: .id),
            name: try fields.decode(String.self, forKey: .name),
            rawArguments: try fields.decode(String.self, forKey: .arguments)
        )
        extraContent = try fields.decodeIfPresent(JSONValue.self, forKey: .extra)
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encode(rawArguments, forKey: .arguments)
        try fields.encodeIfPresent(extraContent, forKey: .extra)
    }
}

extension ThinkingBlock: Codable {
    private enum CodingKeys: String, CodingKey { case text, signature, redacted }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if let data = try fields.decodeIfPresent(String.self, forKey: .redacted) {
            self = .redacted(data: data)
        } else {
            self = .thinking(
                text: try fields.decode(String.self, forKey: .text),
                signature: try fields.decode(String.self, forKey: .signature)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .thinking(let text, let signature):
            try fields.encode(text, forKey: .text)
            try fields.encode(signature, forKey: .signature)
        case .redacted(let data):
            try fields.encode(data, forKey: .redacted)
        }
    }
}

extension ChatMessage: Codable {
    private enum CodingKeys: String, CodingKey { case role, content, parts, calls, thinking, callID, name }
    private enum Role: String, Codable { case system, user, assistant, tool }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(Role.self, forKey: .role) {
        case .system:
            self = .system(try fields.decode(String.self, forKey: .content))
        case .user:
            self = .user(try fields.decode([ContentPart].self, forKey: .parts))
        case .assistant:
            self = .assistant(
                content: try fields.decodeIfPresent(String.self, forKey: .content),
                toolCalls: try fields.decode([ToolCall].self, forKey: .calls),
                thinkingBlocks: try fields.decode([ThinkingBlock].self, forKey: .thinking)
            )
        case .tool:
            self = .tool(
                callID: try fields.decode(String.self, forKey: .callID),
                name: try fields.decode(String.self, forKey: .name),
                content: try fields.decode(String.self, forKey: .content)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .system(let text):
            try fields.encode(Role.system, forKey: .role)
            try fields.encode(text, forKey: .content)
        case .user(let parts):
            try fields.encode(Role.user, forKey: .role)
            try fields.encode(parts, forKey: .parts)
        case .assistant(let content, let calls, let thinking):
            try fields.encode(Role.assistant, forKey: .role)
            try fields.encodeIfPresent(content, forKey: .content)
            try fields.encode(calls, forKey: .calls)
            try fields.encode(thinking, forKey: .thinking)
        case .tool(let callID, let name, let content):
            try fields.encode(Role.tool, forKey: .role)
            try fields.encode(callID, forKey: .callID)
            try fields.encode(name, forKey: .name)
            try fields.encode(content, forKey: .content)
        }
    }
}
