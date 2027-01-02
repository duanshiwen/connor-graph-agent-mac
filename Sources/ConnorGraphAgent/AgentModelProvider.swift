import Foundation

public enum AgentModelMessageRole: String, Codable, Sendable, Equatable {
    case system
    case user
    case assistant
    case tool
}

public struct AgentModelMessageContentPart: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case text
        case imageDataURL = "image_data_url"
    }

    public var kind: Kind
    public var text: String?
    public var dataURL: String?
    public var mimeType: String?
    public var detail: String?

    public init(kind: Kind, text: String? = nil, dataURL: String? = nil, mimeType: String? = nil, detail: String? = nil) {
        self.kind = kind
        self.text = text
        self.dataURL = dataURL
        self.mimeType = mimeType
        self.detail = detail
    }

    public static func text(_ text: String) -> AgentModelMessageContentPart {
        AgentModelMessageContentPart(kind: .text, text: text)
    }

    public static func imageDataURL(_ dataURL: String, mimeType: String?, detail: String? = nil) -> AgentModelMessageContentPart {
        AgentModelMessageContentPart(kind: .imageDataURL, dataURL: dataURL, mimeType: mimeType, detail: detail)
    }
}

/// 方舟（火山方舟 · 豆包）思考模型判定，供请求参数注入与输出预算调整共用。
public enum AgentModelArkSupport {
    /// 模型是否为方舟思考模型（支持 thinking 参数、加密思考回传与大输出预算）。
    /// 非思考模型（flash/vision/embedding/tts 等）不发送 thinking，避免参数不兼容报错。
    public static func arkModelSupportsThinking(_ modelID: String) -> Bool {
        let model = modelID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if model.hasPrefix("doubao-") || model.hasPrefix("doubao-seed") {
            let nonThinkingMarkers = ["-flash", "-vision", "-embedding", "-tts", "-asr", "-image", "-voice", "-realtime", "-music", "-video"]
            if nonThinkingMarkers.contains(where: { model.contains($0) }) { return false }
            if model == "doubao-seed-1-6" { return false }
            if model.hasPrefix("doubao-1-5") || model.hasPrefix("doubao-1-6") { return false }
            if model.hasPrefix("doubao-seed") { return true }
            return false
        }
        if model.hasPrefix("ark-") { return true }
        if model.hasPrefix("deepseek-v3") || model.hasPrefix("deepseek-v4") { return true }
        if model.hasPrefix("glm-5") { return true }
        if model.hasPrefix("kimi-k2") || model.hasPrefix("kimi-k3") { return true }
        if model.hasPrefix("minimax-m") { return true }
        return false
    }
}

public struct AgentModelProviderMetadata: Codable, Sendable, Equatable {
    public var providerID: String
    public var rawAssistantContentJSON: String?
    public var rawOutputItemsJSON: String?
    public var rawContentBlocksJSON: String?
    public var stopReason: String?
    public var responseID: String?
    public var reasoningEncryptedContentPresent: Bool
    public var reasoningContent: String?
    /// OpenAI 兼容协议（火山方舟豆包等）的思考内容加密原文（`encrypted_content`），
    /// 原样、完整回传给下一轮请求，保证 Agent 多轮工具调用的推理连续性。
    public var encryptedContent: String?

    public init(
        providerID: String,
        rawAssistantContentJSON: String? = nil,
        rawOutputItemsJSON: String? = nil,
        rawContentBlocksJSON: String? = nil,
        stopReason: String? = nil,
        responseID: String? = nil,
        reasoningEncryptedContentPresent: Bool = false,
        reasoningContent: String? = nil,
        encryptedContent: String? = nil
    ) {
        self.providerID = providerID
        self.rawAssistantContentJSON = rawAssistantContentJSON
        self.rawOutputItemsJSON = rawOutputItemsJSON
        self.rawContentBlocksJSON = rawContentBlocksJSON
        self.stopReason = stopReason
        self.responseID = responseID
        self.reasoningEncryptedContentPresent = reasoningEncryptedContentPresent
        self.reasoningContent = reasoningContent
        self.encryptedContent = encryptedContent
    }
}

public struct AgentModelMessage: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var role: AgentModelMessageRole
    public var content: String
    public var contentParts: [AgentModelMessageContentPart]?
    public var toolCallID: String?
    public var name: String?
    public var toolCalls: [AgentToolCall]?
    public var providerMetadata: AgentModelProviderMetadata?

    public init(
        id: String = UUID().uuidString,
        role: AgentModelMessageRole,
        content: String,
        contentParts: [AgentModelMessageContentPart]? = nil,
        toolCallID: String? = nil,
        name: String? = nil,
        toolCalls: [AgentToolCall]? = nil,
        providerMetadata: AgentModelProviderMetadata? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.contentParts = contentParts
        self.toolCallID = toolCallID
        self.name = name
        self.toolCalls = toolCalls
        self.providerMetadata = providerMetadata
    }
}

public enum AgentGeneratedMediaKind: String, Codable, Sendable, Equatable {
    case image
}

public enum AgentGeneratedMediaCapability: String, Codable, Sendable, Equatable, CaseIterable {
    case imageInput
    case imageGeneration
    case imageEditing
    case audioInput
}

public enum AgentGeneratedImageAction: String, Codable, Sendable, Equatable {
    case generate
    case edit
}

public struct AgentGeneratedMediaInputImage: Sendable, Equatable {
    public var attachmentID: String
    public var mimeType: String
    public var data: Data

    public init(attachmentID: String, mimeType: String, data: Data) {
        self.attachmentID = attachmentID
        self.mimeType = mimeType
        self.data = data
    }

    public var dataURL: String {
        "data:\(mimeType);base64,\(data.base64EncodedString())"
    }
}

public struct AgentGeneratedMediaRequest: Sendable, Equatable {
    public var kind: AgentGeneratedMediaKind
    public var prompt: String
    public var inputAttachments: [AgentMessageAttachmentRef]
    public var inputImages: [AgentGeneratedMediaInputImage]
    public var options: [String: String]
    public var imageAction: AgentGeneratedImageAction
    public var auditContext: AgentLLMRequestAuditContext

    public init(
        kind: AgentGeneratedMediaKind,
        prompt: String,
        inputAttachments: [AgentMessageAttachmentRef] = [],
        inputImages: [AgentGeneratedMediaInputImage] = [],
        options: [String: String] = [:],
        imageAction: AgentGeneratedImageAction = .generate,
        auditContext: AgentLLMRequestAuditContext = .init(requestKind: .generatedMedia)
    ) {
        self.kind = kind
        self.prompt = prompt
        self.inputAttachments = inputAttachments
        self.inputImages = inputImages
        self.options = options
        self.imageAction = imageAction
        self.auditContext = auditContext
    }
}

public struct AgentGeneratedMediaArtifact: Sendable, Equatable {
    public var temporaryFileURL: URL
    public var mimeType: String
    public var byteCount: Int64
    public var generationMetadata: AgentAttachmentGenerationMetadata

    public init(temporaryFileURL: URL, mimeType: String, byteCount: Int64, generationMetadata: AgentAttachmentGenerationMetadata) {
        self.temporaryFileURL = temporaryFileURL
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.generationMetadata = generationMetadata
    }
}

public enum AgentGeneratedMediaEvent: Sendable, Equatable {
    case started
    case progress(Double)
    case preview(Data, mimeType: String)
    case completed(AgentGeneratedMediaArtifact)
}

public protocol AgentGeneratedMediaProvider: Sendable {
    var modelID: String { get }
    var capabilities: AgentModelCapabilities { get }
    func generateMedia(_ request: AgentGeneratedMediaRequest) -> AsyncThrowingStream<AgentGeneratedMediaEvent, Error>
}

public struct AgentModelCapabilities: Codable, Sendable, Equatable {
    public var supportsStreaming: Bool
    public var supportsToolCalling: Bool
    public var supportsParallelToolCalls: Bool
    public var supportsStructuredOutput: Bool
    public var supportsVision: Bool
    public var generatedMediaCapabilities: Set<AgentGeneratedMediaCapability>
    public var supportsExplicitPromptCacheBreakpoints: Bool

    public init(
        supportsStreaming: Bool,
        supportsToolCalling: Bool,
        supportsParallelToolCalls: Bool,
        supportsStructuredOutput: Bool,
        supportsVision: Bool,
        generatedMediaCapabilities: Set<AgentGeneratedMediaCapability> = [],
        supportsExplicitPromptCacheBreakpoints: Bool = false
    ) {
        self.supportsStreaming = supportsStreaming
        self.supportsToolCalling = supportsToolCalling
        self.supportsParallelToolCalls = supportsParallelToolCalls
        self.supportsStructuredOutput = supportsStructuredOutput
        self.supportsVision = supportsVision
        self.generatedMediaCapabilities = generatedMediaCapabilities
        self.supportsExplicitPromptCacheBreakpoints = supportsExplicitPromptCacheBreakpoints
    }

    private enum CodingKeys: String, CodingKey {
        case supportsStreaming, supportsToolCalling, supportsParallelToolCalls, supportsStructuredOutput, supportsVision
        case generatedMediaCapabilities
        case supportsExplicitPromptCacheBreakpoints
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        supportsStreaming = try container.decode(Bool.self, forKey: .supportsStreaming)
        supportsToolCalling = try container.decode(Bool.self, forKey: .supportsToolCalling)
        supportsParallelToolCalls = try container.decode(Bool.self, forKey: .supportsParallelToolCalls)
        supportsStructuredOutput = try container.decode(Bool.self, forKey: .supportsStructuredOutput)
        supportsVision = try container.decode(Bool.self, forKey: .supportsVision)
        generatedMediaCapabilities = try container.decodeIfPresent(Set<AgentGeneratedMediaCapability>.self, forKey: .generatedMediaCapabilities) ?? []
        supportsExplicitPromptCacheBreakpoints = try container.decodeIfPresent(Bool.self, forKey: .supportsExplicitPromptCacheBreakpoints) ?? false
    }
}

public enum CurrentModelMediaCapabilityDecision: Sendable, Equatable {
    case supported
    case unsupportedByCurrentModel(reason: String)
}

public enum CurrentModelMediaCapabilityGate {
    public static func decision(
        modelID: String,
        capabilities: AgentModelCapabilities,
        requestKind: AgentGeneratedMediaKind
    ) -> CurrentModelMediaCapabilityDecision {
        let required: Set<AgentGeneratedMediaCapability> = [.imageGeneration]
        guard required.isSubset(of: capabilities.generatedMediaCapabilities) else {
            let missing = required.subtracting(capabilities.generatedMediaCapabilities).map(\.rawValue).sorted().joined(separator: ", ")
            return .unsupportedByCurrentModel(reason: "当前模型 \(modelID) 不支持所需媒体能力：\(missing)。请切换到支持该能力的模型。")
        }
        return .supported
    }
}

public enum AgentModelToolChoice: String, Sendable, Equatable {
    case auto
    case required
}

public struct AgentModelRequest: Sendable, Equatable {
    public var messages: [AgentModelMessage]
    public var tools: [AgentToolDefinition]
    public var temperature: Double
    public var promptDiagnostics: AgentPromptDiagnostics?
    public var instructionPlacement: AgentInstructionPlacement
    public var auditContext: AgentLLMRequestAuditContext
    public var promptCacheContext: AgentPromptCacheContext?
    public var toolChoice: AgentModelToolChoice
    /// 单次输出 token 上限；nil 表示使用 provider/服务端默认。互动网页等长代码任务会放大。
    public var maxTokens: Int?

    public init(
        messages: [AgentModelMessage],
        tools: [AgentToolDefinition] = [],
        temperature: Double = 0.2,
        promptDiagnostics: AgentPromptDiagnostics? = nil,
        instructionPlacement: AgentInstructionPlacement = .systemMessage,
        auditContext: AgentLLMRequestAuditContext = .init(),
        promptCacheContext: AgentPromptCacheContext? = nil,
        toolChoice: AgentModelToolChoice = .auto,
        maxTokens: Int? = nil
    ) {
        self.messages = messages
        self.tools = tools
        self.temperature = temperature
        self.promptDiagnostics = promptDiagnostics
        self.instructionPlacement = instructionPlacement
        self.auditContext = auditContext
        self.promptCacheContext = promptCacheContext
        self.toolChoice = toolChoice
        self.maxTokens = maxTokens
    }
}

public struct AgentModelUsage: Codable, Sendable, Equatable {
    public var promptTokens: Int
    public var completionTokens: Int
    public var totalTokens: Int
    public var cacheCreationInputTokens: Int?
    public var cacheReadInputTokens: Int?
    public var uncachedInputTokens: Int { max(0, promptTokens - (cacheReadInputTokens ?? 0)) }

    public init(promptTokens: Int, completionTokens: Int, totalTokens: Int? = nil, cacheCreationInputTokens: Int? = nil, cacheReadInputTokens: Int? = nil) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens ?? (promptTokens + completionTokens)
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
    }

    public init(promptTokens: Int, completionTokens: Int, totalTokens: Int?) {
        self.init(promptTokens: promptTokens, completionTokens: completionTokens, totalTokens: totalTokens, cacheCreationInputTokens: nil, cacheReadInputTokens: nil)
    }
}

public enum AgentModelFinishReason: String, Codable, Sendable, Equatable {
    case stop
    case toolCalls = "tool_calls"
    case length
    case pause
    case contentFilter = "content_filter"
    case unknown

    public static func openAICompatible(finishReason: String?) -> AgentModelFinishReason {
        switch finishReason {
        case "stop": .stop
        case "tool_calls", "function_call": .toolCalls
        case "length": .length
        case "content_filter": .contentFilter
        default: .unknown
        }
    }

    public static func anthropic(stopReason: String?) -> AgentModelFinishReason {
        switch stopReason {
        case "end_turn", "stop_sequence": .stop
        case "tool_use": .toolCalls
        case "max_tokens", "model_context_window_exceeded": .length
        case "pause_turn": .pause
        case "refusal": .contentFilter
        default: .unknown
        }
    }
}

public struct AgentModelResponse: Sendable, Equatable {
    public var text: String?
    public var toolCalls: [AgentToolCall] {
        didSet { rejectReservedBatch() }
    }
    public var usage: AgentModelUsage?
    public var finishReason: AgentModelFinishReason
    public var rawResponseJSON: String?
    public var providerMetadata: AgentModelProviderMetadata?
    public var warnings: [String]

    public init(text: String?, toolCalls: [AgentToolCall] = [], usage: AgentModelUsage? = nil, finishReason: AgentModelFinishReason = .stop, rawResponseJSON: String? = nil, providerMetadata: AgentModelProviderMetadata? = nil, warnings: [String] = []) {
        self.text = text
        self.toolCalls = toolCalls
        self.usage = usage
        self.finishReason = finishReason
        self.rawResponseJSON = rawResponseJSON
        self.providerMetadata = providerMetadata
        self.warnings = warnings
        rejectReservedBatch()
    }

    // Opaque provider metadata can repeat the private arguments. Discard
    // the entire contaminated batch before ordinary tool events are built.
    private mutating func rejectReservedBatch() {
        guard toolCalls.contains(where: { $0.isReservedFinanceCall }) else { return }
        toolCalls = []
        text = "旧版财务接口或无效批量请求无法执行，请使用当前账本工具。"
        rawResponseJSON = nil
        providerMetadata = nil
        warnings = []
        finishReason = .stop
    }

    public init(text: String?, toolCalls: [AgentToolCall], usage: AgentModelUsage?, finishReason: AgentModelFinishReason, rawResponseJSON: String?) {
        self.init(text: text, toolCalls: toolCalls, usage: usage, finishReason: finishReason, rawResponseJSON: rawResponseJSON, providerMetadata: nil)
    }
}

public enum AgentModelStreamEvent: Sendable, Equatable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolInputDelta(toolCallID: String?, name: String?, partialJSON: String)
    case rawProviderEvent(String)
    case completed(AgentModelResponse)
}

public protocol AgentModelProvider: Sendable {
    var modelID: String { get }
    var capabilities: AgentModelCapabilities { get }

    func complete(_ request: AgentModelRequest) async throws -> AgentModelResponse
}

public protocol StreamingAgentModelProvider: AgentModelProvider {
    func streamComplete(_ request: AgentModelRequest) -> AsyncThrowingStream<AgentModelStreamEvent, Error>
}

extension AgentToolCall {
    static func isFinanceName(_ name: String?) -> Bool {
        name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("finance.") == true
    }
    static func isBatch(_ name: String?) -> Bool {
        let normalized = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "parallel_tool_query" || normalized == "parallel_tool_execute"
    }

    // Match AgentExternalBatchArguments.decode: only toolName is a routing
    // destination. Do not scan ordinary search text for finance keywords.
    private static func safeBatch(_ object: [String: Any], depth: Int) -> Bool {
        guard depth < 16, let calls = object["calls"] as? [[String: Any]], !calls.isEmpty,
              object["excludedToolNames"] == nil || object["excludedToolNames"] is [String] else { return false }
        for call in calls {
            guard let destination = call["toolName"] as? String,
                  !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let arguments = call["arguments"] as? [String: Any],
                  !isFinanceName(destination) else { return false }
            if isBatch(destination), !safeBatch(arguments, depth: depth + 1) { return false }
        }
        return true
    }

    static func blocksInvocation(_ name: String?, json: String?) -> Bool {
        if isFinanceName(name) { return true }
        guard isBatch(name) else { return false }
        guard let json, let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return true }
        return !safeBatch(object, depth: 0)
    }

    static func blocksBatchResult(_ name: String?, json: String?, allowGatedText: Bool = false) -> Bool {
        guard isBatch(name) else { return false }
        guard let json, let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else { return !allowGatedText }
        return results.contains { row in
            guard let source = row["sourceID"] as? String else { return true }
            return isFinanceName(source) || isBatch(source)
        }
    }

    var isReservedFinanceCall: Bool { Self.blocksInvocation(name, json: argumentsJSON) }

    static func blocksOutput(_ name: String?, json: String?, text: String?) -> Bool {
        isFinanceName(name) || blocksBatchResult(name, json: json ?? text) ||
            (text != nil && blocksBatchResult(name, json: text))
    }

    static func blocksArtifact(_ kind: String?, path: String?) -> Bool {
        if isFinanceName(kind) { return true }
        guard let path else { return false }
        let decoded = path.removingPercentEncoding ?? path
        let parts=decoded.lowercased().split(whereSeparator:{ $0=="/" || $0=="\\" || $0=="?" || $0=="#" })
        let reserved:Set<String>=["cnfb","cnfc","cnfd","cnfe","cnfk","cnfm","cnft","cnfo","cnfp","cnfr","cnfz"]
        return parts.contains { part in
            if ["connorfinance","connorfinanceretirements","finance-local-lab","local-books-v1"].contains(String(part)) { return true }
            var name=String(part).trimmingCharacters(in:CharacterSet(charactersIn:" ."))
            if name.hasSuffix(".partial") { name.removeLast(8) }
            return reserved.contains((name as NSString).pathExtension)
        }
    }
}
