import Foundation
import ConnorGraphSearch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// TokenDance（词元跳动）应用归因：官方通过 `X-App-URL` 请求头识别调用来自哪个应用，
/// 请求维度优先于 API Key 维度（https://tokendance.space/docs/app-attribution）。
/// 康纳同学 Mac/Android 双端统一使用该 App URL，保证 TokenDance 侧调用可稳定归集到康纳同学。
public let connorTokenDanceAppURL = "https://duanshiwen.github.io/connor-graph-agent-mac/"

/// TokenDance（词元跳动）网关主机判定：命中时附加 `X-App-URL` 应用归因请求头。
func isTokenDanceEndpointHost(_ url: URL) -> Bool {
    url.host?.lowercased() == "tokendance.space"
}

public enum OpenAICompatibleAPIKeyHeaderKind: String, Sendable, Equatable, Codable, CaseIterable {
    case bearer
    case apiKey = "api-key"
}

public struct OpenAICompatibleConfig: Sendable, Equatable {
    public var baseURL: URL
    public var apiKey: String
    public var model: String
    public var extraHeaders: [String: String]
    public var apiKeyHeaderKind: OpenAICompatibleAPIKeyHeaderKind
    public var reasoningEffort: String?
    public var requestTimeout: TimeInterval
    public var explicitVisionSupport: Bool?
    /// 显式发送 `thinking: {"type": "enabled"}`（方舟豆包思考模型）。nil 不发送。
    public var thinkingEnabled: Bool?
    /// 采样参数 `top_p`，nil 不发送（方舟推荐 0.95）。
    public var topP: Double?
    /// 采样参数 `temperature` 覆盖值，nil 沿用请求自带值（方舟推荐 1.0）。
    public var temperatureOverride: Double?

    public init(
        baseURL: URL,
        apiKey: String,
        model: String,
        extraHeaders: [String: String] = [:],
        apiKeyHeaderKind: OpenAICompatibleAPIKeyHeaderKind = .bearer,
        reasoningEffort: String? = nil,
        explicitVisionSupport: Bool? = nil,
        thinkingEnabled: Bool? = nil,
        topP: Double? = nil,
        temperatureOverride: Double? = nil
    ) {
        self.init(
            baseURL: baseURL,
            apiKey: apiKey,
            model: model,
            extraHeaders: extraHeaders,
            apiKeyHeaderKind: apiKeyHeaderKind,
            reasoningEffort: reasoningEffort,
            requestTimeout: 300,
            explicitVisionSupport: explicitVisionSupport,
            thinkingEnabled: thinkingEnabled,
            topP: topP,
            temperatureOverride: temperatureOverride
        )
    }

    public init(
        baseURL: URL,
        apiKey: String,
        model: String,
        extraHeaders: [String: String] = [:],
        apiKeyHeaderKind: OpenAICompatibleAPIKeyHeaderKind = .bearer,
        reasoningEffort: String? = nil,
        requestTimeout: TimeInterval,
        explicitVisionSupport: Bool? = nil,
        thinkingEnabled: Bool? = nil,
        topP: Double? = nil,
        temperatureOverride: Double? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.extraHeaders = extraHeaders
        self.apiKeyHeaderKind = apiKeyHeaderKind
        self.reasoningEffort = reasoningEffort
        self.requestTimeout = requestTimeout
        self.explicitVisionSupport = explicitVisionSupport
        self.thinkingEnabled = thinkingEnabled
        self.topP = topP
        self.temperatureOverride = temperatureOverride
    }

    public var requestModel: String {
        model
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func fromEnvironment(_ environment: [String: String]) throws -> OpenAICompatibleConfig {
        guard let apiKey = environment["CONNOR_LLM_API_KEY"], !apiKey.isEmpty else {
            throw OpenAICompatibleProviderError.missingAPIKey
        }
        let baseURLString = environment["CONNOR_LLM_BASE_URL"] ?? "https://api.openai.com/v1"
        guard let baseURL = URL(string: baseURLString) else {
            throw OpenAICompatibleProviderError.invalidBaseURL(baseURLString)
        }
        let model = environment["CONNOR_LLM_MODEL"] ?? "gpt-4o-mini"
        return OpenAICompatibleConfig(baseURL: baseURL, apiKey: apiKey, model: model)
    }

    public static func optionalFromEnvironment(_ environment: [String: String]) throws -> OpenAICompatibleConfig? {
        guard let apiKey = environment["CONNOR_LLM_API_KEY"], !apiKey.isEmpty else {
            return nil
        }
        return try fromEnvironment(environment)
    }
}

/// Only expose known provider reasons. Raw error payloads may contain credentials.
public struct ModelServiceFailure: LocalizedError, CustomStringConvertible, Sendable {
    let model: String
    let reason: String?

    public var errorDescription: String? { description }
    public var description: String {
        let prefix = "模型服务（\(model)）"
        switch reason {
        case "insufficient_quota", "insufficient_balance", "billing_hard_limit_reached":
            return prefix + "额度不足，请检查用量或余额。"
        case "invalid_api_key", "authentication_error":
            return prefix + "鉴权失败，请检查连接密钥。"
        case "model_not_found", "permission_denied":
            return prefix + "无法访问该模型，请检查模型编号和权限。"
        case "context_length_exceeded":
            return prefix + "上下文过长，请缩短输入。"
        case "network_error":
            return prefix + "返回网络错误（network_error），未能完成回复。请稍后重试或切换模型。"
        case "content_filter", "content_filtered":
            return prefix + "因内容限制停止回复。请调整提问后重试。"
        case "rate_limit_exceeded", "rate_limit":
            return prefix + "当前请求过于频繁，请稍后重试或切换模型。"
        case "server_error", "internal_error", "overloaded":
            return prefix + "暂时不可用，请稍后重试或切换模型。"
        default:
            return prefix + "未能完成回复，请稍后重试或切换模型。"
        }
    }

    static func checkFinish(_ reason: String?, model: String) throws {
        switch reason {
        case "network_error", "server_error", "internal_error", "overloaded", "error", "rate_limit_exceeded", "rate_limit":
            throw ModelServiceFailure(model:model, reason:reason)
        default: break
        }
    }
}

public enum OpenAICompatibleProviderError: Error, Equatable, Sendable {
    case missingAPIKey
    case invalidBaseURL(String)
    case invalidResponse
    case streamError(String)
    case incompleteStream
    case httpStatus(Int, message: String?)
    case missingAssistantMessage
    case unsupportedVisionInput(model: String, reason: String)
}

extension OpenAICompatibleProviderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Missing OpenAI-compatible API key."
        case let .invalidBaseURL(value):
            return "Invalid OpenAI-compatible base URL: \(value)"
        case let .streamError(message):
            return "模型服务商返回流式错误：\(message)"
        case .incompleteStream:
            return "模型流式响应未收到结束标记，请重试。"
        case .invalidResponse:
            return "OpenAI-compatible provider returned an invalid response."
        case let .httpStatus(code, message):
            if let message, !message.isEmpty {
                return "HTTP \(code): \(message)"
            }
            return "HTTP \(code)"
        case .missingAssistantMessage:
            return "OpenAI-compatible provider response did not include an assistant message."
        case let .unsupportedVisionInput(model, reason):
            return "OpenAI-compatible model \(model) cannot receive image input: \(reason)"
        }
    }
}

public struct LLMProviderHealthCheckResult: Sendable, Equatable {
    public var ok: Bool
    public var model: String
    public var message: String

    public init(ok: Bool, model: String, message: String) {
        self.ok = ok
        self.model = model
        self.message = message
    }
}

public struct AgentHTTPRequest: Sendable, Equatable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: Data
    public var timeoutInterval: TimeInterval?

    public init(url: URL, method: String, headers: [String: String], body: Data, timeoutInterval: TimeInterval? = nil) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeoutInterval = timeoutInterval
    }
}

public struct AgentHTTPResponse: Sendable, Equatable {
    public var statusCode: Int
    public var body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }
}

public protocol AgentHTTPClient: Sendable {
    mutating func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse
}

public struct URLSessionAgentHTTPClient: AgentHTTPClient, Sendable, Equatable {
    public var proxyURLString: String?
    public init(proxyURLString: String? = nil) { self.proxyURLString = proxyURLString }

    public mutating func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        var urlRequest = request.timeoutInterval.map { URLRequest(url: request.url, timeoutInterval: $0) } ?? URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        let session = try AgentHTTPProxy.session(proxyURLString: proxyURLString)
        defer { if proxyURLString != nil { session.finishTasksAndInvalidate() } }
        let (data, response) = try await session.data(for: urlRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OpenAICompatibleProviderError.invalidResponse
        }
        return AgentHTTPResponse(statusCode: httpResponse.statusCode, body: data)
    }
}

public struct OpenAICompatibleProvider<Client: AgentHTTPClient>: LLMProvider, StreamingAgentModelProvider, Sendable {
    public var config: OpenAICompatibleConfig
    public var httpClient: Client
    public var sseClient: (any AgentSSEHTTPClient)?

    public var modelID: String { config.requestModel }
    public var capabilityProfile: AgentModelCapabilityProfile {
        AgentModelCapabilityKernel.profile(providerKind: .openAICompatible, modelID: config.requestModel, explicitVisionSupport: config.explicitVisionSupport)
    }
    public var capabilities: AgentModelCapabilities { capabilityProfile.agentCapabilities }

    public init(config: OpenAICompatibleConfig, httpClient: Client) {
        self.init(config: config, httpClient: httpClient, sseClient: nil)
    }

    public init(config: OpenAICompatibleConfig, httpClient: Client, sseClient: (any AgentSSEHTTPClient)?) {
        self.config = config
        self.httpClient = httpClient
        self.sseClient = sseClient
    }

    public func complete(prompt: String, context: AgentContext) async throws -> LLMResponse {
        let request = try makeRequest(prompt: prompt, context: context)
        let response = try await sendWithGLMParameterFallback(request)
        if response.statusCode < 200 || response.statusCode >= 300 {
            throw OpenAICompatibleProviderError.httpStatus(response.statusCode, message: Self.errorMessage(from: response.body))
        }
        let text = try parseResponse(response.body)
        return LLMResponse(text: text, citations: [])
    }

    public func complete(_ request: AgentModelRequest) async throws -> AgentModelResponse {
        try await completeWithTools(request)
    }

    private static var visionDegradationWarning: String { "⚠️ 当前模型不支持图片输入，已自动发送文字内容。图片内容已忽略。" }

    public func completeWithTools(_ modelRequest: AgentModelRequest) async throws -> AgentModelResponse {
        do {
            let request = try makeToolCallingRequest(modelRequest)
            let response = try await sendWithGLMParameterFallback(request)
            if response.statusCode < 200 || response.statusCode >= 300 {
                throw OpenAICompatibleProviderError.httpStatus(response.statusCode, message: Self.errorMessage(from: response.body))
            }
            return try parseToolCallingResponse(response.body)
        } catch OpenAICompatibleProviderError.unsupportedVisionInput {
            guard modelRequest.containsImageInput else { throw OpenAICompatibleProviderError.unsupportedVisionInput(model: capabilityProfile.modelID, reason: "vision not supported") }
            let stripped = modelRequest.stripImageContent()
            let request = try makeToolCallingRequest(stripped)
            let response = try await sendWithGLMParameterFallback(request)
            if response.statusCode < 200 || response.statusCode >= 300 {
                throw OpenAICompatibleProviderError.httpStatus(response.statusCode, message: Self.errorMessage(from: response.body))
            }
            var result = try parseToolCallingResponse(response.body)
            result.warnings.append(Self.visionDegradationWarning)
            return result
        }
    }

    public func streamComplete(_ request: AgentModelRequest) -> AsyncThrowingStream<AgentModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    guard let sseClient else {
                        continuation.yield(.completed(try await complete(request)))
                        continuation.finish()
                        return
                    }
                    do {
                        let httpRequest = try makeToolCallingRequest(request, stream: true)
                        let frames = streamWithGLMParameterFallback(httpRequest, client: sseClient)
                        var accumulator = OpenAIChatCompletionStreamAccumulator()
                        var receivedDone = false
                        for try await frame in frames {
                            for payload in OpenAISSEParser.payloads(from: frame) {
                                guard payload != "[DONE]" else { receivedDone = true; continue }
                                let chunk = try Self.decodeStreamChunk(payload)
                                for choice in chunk.choices { try ModelServiceFailure.checkFinish(choice.finishReason, model:modelID) }
                                for event in accumulator.append(chunk: chunk, rawJSON: payload) {
                                    continuation.yield(event)
                                }
                            }
                        }
                        guard receivedDone || accumulator.hasFinishReason else { throw OpenAICompatibleProviderError.incompleteStream }
                        continuation.yield(.completed(accumulator.response()))
                        continuation.finish()
                    } catch OpenAICompatibleProviderError.unsupportedVisionInput {
                        guard request.containsImageInput else { throw OpenAICompatibleProviderError.unsupportedVisionInput(model: capabilityProfile.modelID, reason: "vision not supported") }
                        let stripped = request.stripImageContent()
                        let httpRequest = try makeToolCallingRequest(stripped, stream: true)
                        let frames = streamWithGLMParameterFallback(httpRequest, client: sseClient)
                        var accumulator = OpenAIChatCompletionStreamAccumulator()
                        var receivedDone = false
                        for try await frame in frames {
                            for payload in OpenAISSEParser.payloads(from: frame) {
                                guard payload != "[DONE]" else { receivedDone = true; continue }
                                let chunk = try Self.decodeStreamChunk(payload)
                                for choice in chunk.choices { try ModelServiceFailure.checkFinish(choice.finishReason, model:modelID) }
                                for event in accumulator.append(chunk: chunk, rawJSON: payload) {
                                    continuation.yield(event)
                                }
                            }
                        }
                        guard receivedDone || accumulator.hasFinishReason else { throw OpenAICompatibleProviderError.incompleteStream }
                        var finalResponse = accumulator.response()
                        finalResponse.warnings.append(Self.visionDegradationWarning)
                        continuation.yield(.completed(finalResponse))
                        continuation.finish()
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // Agent Plan may reject model-specific optional controls with a generic 400.
    // Retry only validation failures before any stream frame, keeping the model,
    // messages, tools and output budget intact. The model supplies its defaults.
    private func glmDefaultParametersRequest(_ request: AgentHTTPRequest, error: Error) -> AgentHTTPRequest? {
        guard isGLM53,
              let host = config.baseURL.host?.lowercased(),
              host == "volces.com" || host.hasSuffix(".volces.com"),
              let providerError = error as? OpenAICompatibleProviderError,
              case let .httpStatus(status, message) = providerError,
              status == 400 || status == 422,
              let message,
              message.lowercased().contains("parameter") || message.contains("参数"),
              var body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else { return nil }
        let optionalControls = ["thinking", "reasoning_effort", "temperature", "top_p"]
        guard optionalControls.contains(where: { body[$0] != nil }) else { return nil }
        for key in optionalControls { body.removeValue(forKey: key) }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        var fallback = request
        fallback.body = data
        return fallback
    }

    private func sendWithGLMParameterFallback(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        var client = httpClient
        let response = try await client.send(request)
        let error = OpenAICompatibleProviderError.httpStatus(response.statusCode, message: Self.errorMessage(from: response.body))
        guard let fallback = glmDefaultParametersRequest(request, error: error) else { return response }
        try Task.checkCancellation()
        return try await client.send(fallback)
    }

    private func streamWithGLMParameterFallback(_ request: AgentHTTPRequest, client: any AgentSSEHTTPClient) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var receivedFrame = false
                do {
                    do {
                        for try await frame in try await client.stream(request) {
                            receivedFrame = true
                            continuation.yield(frame)
                        }
                    } catch {
                        guard !receivedFrame, let fallback = glmDefaultParametersRequest(request, error: error) else { throw error }
                        try Task.checkCancellation()
                        for try await frame in try await client.stream(fallback) {
                            continuation.yield(frame)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private static func decodeStreamChunk(_ payload: String) throws -> OpenAIChatCompletionStreamChunk {
        let data = Data(payload.utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAICompatibleProviderError.invalidResponse
        }
        // HTTP 200 streams may carry an error envelope instead of a completion chunk.
        if let error = object["error"], !(error is NSNull) {
            throw OpenAICompatibleProviderError.streamError(Self.errorMessage(from: data) ?? "未知服务端错误")
        }
        if object["type"] as? String == "error" {
            throw OpenAICompatibleProviderError.streamError(Self.errorMessage(from: data) ?? "未知服务端错误")
        }
        return try JSONDecoder().decode(OpenAIChatCompletionStreamChunk.self, from: data)
    }

    public func healthCheck() async throws -> LLMProviderHealthCheckResult {
        let request = try makeHealthCheckRequest()
        let response = try await sendWithGLMParameterFallback(request)
        if response.statusCode < 200 || response.statusCode >= 300 {
            throw OpenAICompatibleProviderError.httpStatus(response.statusCode, message: Self.errorMessage(from: response.body))
        }
        let text = try parseResponse(response.body)
        return LLMProviderHealthCheckResult(
            ok: !text.isEmpty,
            model: config.requestModel,
            message: "Connection OK: \(config.requestModel)"
        )
    }

    private func makeHealthCheckRequest() throws -> AgentHTTPRequest {
        let endpoint = config.baseURL.appendingPathComponent("chat/completions")
        let body = OpenAIChatCompletionRequest(
            model: config.requestModel,
            messages: [
                OpenAIChatMessage(role: "user", content: "Reply with exactly: OK")
            ],
            temperature: nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return AgentHTTPRequest(
            url: endpoint,
            method: "POST",
            headers: requestHeaders(),
            body: try encoder.encode(body),
            timeoutInterval: config.requestTimeout
        )
    }

    private func makeRequest(prompt: String, context: AgentContext) throws -> AgentHTTPRequest {
        let endpoint = config.baseURL.appendingPathComponent("chat/completions")
        let body = OpenAIChatCompletionRequest(
            model: config.requestModel,
            messages: [
                OpenAIChatMessage(role: "system", content: systemPrompt),
                OpenAIChatMessage(role: "user", content: "Question:\n\(prompt)")
            ],
            temperature: resolvedTemperature(requestTemperature: 0.2),
            reasoningEffort: resolvedReasoningEffort,
            thinking: (isGLM53 || config.thinkingEnabled == true) ? OpenAIThinkingConfig() : nil,
            topP: config.topP
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return AgentHTTPRequest(
            url: endpoint,
            method: "POST",
            headers: requestHeaders(),
            body: try encoder.encode(body),
            timeoutInterval: config.requestTimeout
        )
    }

    private var systemPrompt: String {
        AgentInstructionSection.runtimeConnorInstruction
    }

    private func requestHeaders() -> [String: String] {
        var headers = config.extraHeaders
        switch config.apiKeyHeaderKind {
        case .bearer:
            headers["Authorization"] = "Bearer \(config.apiKey)"
        case .apiKey:
            headers["api-key"] = config.apiKey
        }
        headers["Content-Type"] = "application/json"
        if isTokenDanceEndpointHost(config.baseURL) {
            headers["X-App-URL"] = connorTokenDanceAppURL
        }
        return headers
    }

    private func makeToolCallingRequest(_ request: AgentModelRequest, stream: Bool = false) throws -> AgentHTTPRequest {
        try validateVisionSendAllowed(request)
        let endpoint = config.baseURL.appendingPathComponent("chat/completions")
        let messages = AgentModelMessageProtocolRepair.repairing(request.messages).enumerated().map { index, message in
            let role = projectedRole(for: message, index: index, instructionPlacement: request.instructionPlacement)
            return OpenAIChatMessage(
                role: role,
                content: message.content,
                contentParts: message.contentParts,
                toolCallID: message.toolCallID,
                name: message.name,
                reasoningContent: message.providerMetadata?.providerID == "openai-compatible"
                    ? message.providerMetadata?.reasoningContent
                    : nil,
                // 方舟豆包等模型的思考内容加密原文：原样、完整回传，否则不报错但推理效果下降。
                encryptedContent: message.providerMetadata?.providerID == "openai-compatible"
                    ? message.providerMetadata?.encryptedContent
                    : nil,
                toolCalls: message.toolCalls?.map { call in
                    OpenAIToolCall(
                        id: call.id,
                        type: "function",
                        function: OpenAIToolCallFunction(name: call.name, arguments: call.argumentsJSON)
                    )
                }
            )
        }
        let tools = request.tools.map { definition in
            OpenAIToolDefinition(type: "function", function: OpenAIFunctionDefinition(
                name: definition.name,
                description: definition.description,
                parameters: definition.inputSchema.jsonObject
            ))
        }
        let body = OpenAIChatCompletionRequest(
            model: config.requestModel,
            messages: messages,
            temperature: resolvedTemperature(requestTemperature: request.temperature),
            tools: tools.isEmpty ? nil : tools,
            toolChoice: tools.isEmpty || request.toolChoice == .auto || isGLM53
                ? nil
                : request.toolChoice.rawValue,
            reasoningEffort: resolvedReasoningEffort,
            // 默认不发送 max_tokens（由服务端默认决定）；互动网页等长任务显式放大。
            maxTokens: request.maxTokens,
            thinking: (isGLM53 || config.thinkingEnabled == true) ? OpenAIThinkingConfig() : nil,
            topP: config.topP,
            stream: stream
        )
        let data = try JSONSerialization.data(withJSONObject: try body.jsonObject(), options: [.sortedKeys])
        return AgentHTTPRequest(
            url: endpoint,
            method: "POST",
            headers: requestHeaders(),
            body: data,
            timeoutInterval: config.requestTimeout
        )
    }

    private func validateVisionSendAllowed(_ request: AgentModelRequest) throws {
        let profile = capabilityProfile
        switch AgentModelCapabilityKernel.visionSendDecision(profile: profile, request: request) {
        case .allowed:
            return
        case .denied(let reason):
            throw OpenAICompatibleProviderError.unsupportedVisionInput(model: profile.modelID, reason: reason)
        }
    }

    // GLM-5.3 (including Flash/FlashX and dated variants) always reasons and
    // accepts only low/high/max. Apply this at serialization for direct configs
    // as well as saved connections, including OpenAI-compatible gateways.
    private var isGLM53: Bool {
        let model = config.requestModel.lowercased()
        return model == "glm-5.3" || model.hasPrefix("glm-5.3-")
    }

    private var resolvedReasoningEffort: String? {
        guard isGLM53, let effort = config.reasoningEffort else { return config.reasoningEffort }
        switch effort.lowercased() {
        case "none", "minimal", "low": return "low"
        case "medium", "high": return "high"
        case "xhigh", "max": return "max"
        default: return nil // Use the model default rather than sending an invalid enum.
        }
    }

    /// 方舟等供应商配置了 temperature 覆盖值时优先使用覆盖值；否则沿用请求自带值。
    private func resolvedTemperature(requestTemperature: Double?) -> Double? {
        let temperature = config.temperatureOverride ?? requestTemperature
        guard isGLM53, let temperature else { return temperature }
        // GLM accepts [0, 1], while the common OpenAI range extends to 2.
        return (min(1, max(0, temperature)) * 100).rounded() / 100
    }

    private func projectedRole(for message: AgentModelMessage, index: Int, instructionPlacement: AgentInstructionPlacement) -> String {
        guard index == 0, message.role == .system else { return message.role.rawValue }
        switch instructionPlacement {
        case .developerMessage:
            return isGLM53 ? "system" : "developer"
        case .systemMessage, .providerNativeSystem:
            return "system"
        }
    }

    private func parseResponse(_ data: Data) throws -> String {
        let decoded = try JSONDecoder().decode(OpenAIChatCompletionResponse.self, from: data)
        try ModelServiceFailure.checkFinish(decoded.choices.first?.finishReason, model:modelID)
        guard let content = decoded.choices.first?.message.content, !content.isEmpty else {
            throw OpenAICompatibleProviderError.missingAssistantMessage
        }
        return content
    }

    private func parseToolCallingResponse(_ data: Data) throws -> AgentModelResponse {
        let decoded = try JSONDecoder().decode(OpenAIChatCompletionResponse.self, from: data)
        try ModelServiceFailure.checkFinish(decoded.choices.first?.finishReason, model:modelID)
        let choice = decoded.choices.first
        let message = choice?.message
        let structuredToolCalls = message?.toolCalls?.map { call in
            AgentToolCall(id: call.id, name: call.function.name, argumentsJSON: call.function.arguments)
        } ?? []
        let recovered = OpenAITextualToolCallParser.parse(message?.content)
        let toolCalls = structuredToolCalls.isEmpty ? recovered.toolCalls : structuredToolCalls
        let finishReason = toolCalls.isEmpty
            ? AgentModelFinishReason.openAICompatible(finishReason: choice?.finishReason)
            : .toolCalls
        let usage = decoded.usage.map(\.agentModelUsage)
        let reasoning = message?.reasoningContent
        let encrypted = message?.encryptedContent
        let metadata: AgentModelProviderMetadata? = (reasoning == nil && encrypted == nil)
            ? nil
            : AgentModelProviderMetadata(
                providerID: "openai-compatible",
                reasoningContent: reasoning,
                encryptedContent: encrypted
            )
        return AgentModelResponse(
            text: recovered.toolCalls.isEmpty ? message?.content : recovered.text,
            toolCalls: toolCalls,
            usage: usage,
            finishReason: finishReason,
            rawResponseJSON: String(data: data, encoding: .utf8),
            providerMetadata: metadata
        )
    }

    static func errorMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any] {
                if let message = error["message"] as? String, !message.isEmpty {
                    return sanitizedErrorMessage(message)
                }
                if let code = error["code"] as? String, !code.isEmpty {
                    return sanitizedErrorMessage(code)
                }
            }
            if let message = object["message"] as? String, !message.isEmpty {
                return sanitizedErrorMessage(message)
            }
        }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return sanitizedErrorMessage(text)
    }

    private static func sanitizedErrorMessage(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 800 { return trimmed }
        return String(trimmed.prefix(800)) + "…"
    }
}

public extension OpenAICompatibleProvider where Client == URLSessionAgentHTTPClient {
    init(config: OpenAICompatibleConfig) {
        self.init(config: config, httpClient: URLSessionAgentHTTPClient(), sseClient: URLSessionAgentSSEHTTPClient())
    }
}

private struct OpenAIChatCompletionRequest: Encodable {
    var model: String
    var messages: [OpenAIChatMessage]
    var temperature: Double?
    var tools: [OpenAIToolDefinition]?
    var toolChoice: String?
    var reasoningEffort: String?
    var maxTokens: Int?
    var thinking: OpenAIThinkingConfig?
    var topP: Double?
    var stream: Bool?

    init(model: String, messages: [OpenAIChatMessage], temperature: Double? = nil, tools: [OpenAIToolDefinition]? = nil, toolChoice: String? = nil, reasoningEffort: String? = nil, maxTokens: Int? = nil, thinking: OpenAIThinkingConfig? = nil, topP: Double? = nil, stream: Bool? = nil) {
        self.model = model
        self.messages = messages
        self.temperature = temperature
        self.tools = tools
        self.toolChoice = toolChoice
        self.reasoningEffort = reasoningEffort
        self.maxTokens = maxTokens
        self.thinking = thinking
        self.topP = topP
        self.stream = stream
    }

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case temperature
        case tools
        case toolChoice = "tool_choice"
        case reasoningEffort = "reasoning_effort"
        case maxTokens = "max_tokens"
        case thinking
        case topP = "top_p"
        case stream
    }

    func jsonObject() throws -> [String: Any] {
        let data = try JSONEncoder().encode(self)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

/// 方舟 Chat API 的 thinking 参数：`{"type": "enabled"}`，Agent 场景显式开启。
private struct OpenAIThinkingConfig: Encodable {
    var type: String = "enabled"
}

private struct OpenAIChatMessage: Codable {
    var role: String
    var content: String?
    var contentParts: [AgentModelMessageContentPart]?
    var toolCallID: String?
    var name: String?
    var reasoningContent: String?
    var encryptedContent: String?
    var toolCalls: [OpenAIToolCall]?

    init(
        role: String,
        content: String? = nil,
        contentParts: [AgentModelMessageContentPart]? = nil,
        toolCallID: String? = nil,
        name: String? = nil,
        reasoningContent: String? = nil,
        encryptedContent: String? = nil,
        toolCalls: [OpenAIToolCall]? = nil
    ) {
        self.role = role
        self.content = content
        self.contentParts = contentParts
        self.toolCallID = toolCallID
        self.name = name
        self.reasoningContent = reasoningContent
        self.encryptedContent = encryptedContent
        self.toolCalls = toolCalls
    }

    enum CodingKeys: String, CodingKey {
        case role
        case content
        case toolCallID = "tool_call_id"
        case name
        case reasoningContent = "reasoning_content"
        case encryptedContent = "encrypted_content"
        case toolCalls = "tool_calls"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(String.self, forKey: .role)
        content = try? container.decodeIfPresent(String.self, forKey: .content)
        contentParts = nil
        toolCallID = try container.decodeIfPresent(String.self, forKey: .toolCallID)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        reasoningContent = try container.decodeIfPresent(String.self, forKey: .reasoningContent)
        encryptedContent = try container.decodeIfPresent(String.self, forKey: .encryptedContent)
        toolCalls = try container.decodeIfPresent([OpenAIToolCall].self, forKey: .toolCalls)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        if let contentParts, !contentParts.isEmpty {
            try container.encode(contentParts.map(OpenAIChatContentPart.init(part:)), forKey: .content)
        } else {
            try container.encodeIfPresent(content, forKey: .content)
        }
        try container.encodeIfPresent(toolCallID, forKey: .toolCallID)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(reasoningContent, forKey: .reasoningContent)
        try container.encodeIfPresent(encryptedContent, forKey: .encryptedContent)
        try container.encodeIfPresent(toolCalls, forKey: .toolCalls)
    }
}

private struct OpenAIChatContentPart: Encodable {
    var type: String
    var text: String?
    var imageURL: OpenAIChatImageURL?

    init(part: AgentModelMessageContentPart) {
        switch part.kind {
        case .text:
            type = "text"
            text = part.text ?? ""
            imageURL = nil
        case .imageDataURL:
            type = "image_url"
            text = nil
            imageURL = OpenAIChatImageURL(url: part.dataURL ?? "", detail: part.detail)
        }
    }

    enum CodingKeys: String, CodingKey {
        case type
        case text
        case imageURL = "image_url"
    }
}

private struct OpenAIChatImageURL: Encodable {
    var url: String
    var detail: String?
}

private struct OpenAIToolDefinition: Encodable {
    var type: String
    var function: OpenAIFunctionDefinition
}

private struct OpenAIFunctionDefinition: Encodable {
    var name: String
    var description: String
    var parameters: [String: Any]

    enum CodingKeys: String, CodingKey {
        case name
        case description
        case parameters
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        let data = try JSONSerialization.data(withJSONObject: parameters)
        let object = try JSONSerialization.jsonObject(with: data)
        try container.encode(AnyEncodableJSON(object), forKey: .parameters)
    }
}

private struct OpenAIToolCall: Codable {
    var id: String
    var type: String?
    var function: OpenAIToolCallFunction
}

private struct OpenAIToolCallFunction: Codable {
    var name: String
    var arguments: String
}

private struct OpenAIChatCompletionResponse: Decodable {
    var choices: [Choice]
    var usage: Usage?

    struct Choice: Decodable {
        var message: OpenAIChatMessage
        var finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    struct Usage: Decodable {
        var promptTokens: Int
        var completionTokens: Int
        var totalTokens: Int
        var promptTokensDetails: PromptTokensDetails?
        var promptCacheHitTokens: Int?

        struct PromptTokensDetails: Decodable {
            var cachedTokens: Int?

            enum CodingKeys: String, CodingKey {
                case cachedTokens = "cached_tokens"
            }
        }

        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
            case totalTokens = "total_tokens"
            case promptTokensDetails = "prompt_tokens_details"
            case promptCacheHitTokens = "prompt_cache_hit_tokens"
        }

        var agentModelUsage: AgentModelUsage {
            // OpenAI-style endpoints report cached tokens in
            // prompt_tokens_details.cached_tokens; DeepSeek-style endpoints use
            // top-level prompt_cache_hit_tokens. Both are subsets of prompt_tokens.
            AgentModelUsage(
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                totalTokens: totalTokens,
                cacheReadInputTokens: promptTokensDetails?.cachedTokens ?? promptCacheHitTokens
            )
        }
    }
}

private enum OpenAISSEParser {
    static func payloads(from frame: String) -> [String] {
        frame
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { line -> String? in
                guard line.hasPrefix("data:") else { return nil }
                return line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
    }
}

private struct OpenAIChatCompletionStreamChunk: Decodable {
    var choices: [Choice]
    var usage: OpenAIChatCompletionResponse.Usage?

    private enum CodingKeys: String, CodingKey { case choices, usage }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        usage = try container.decodeIfPresent(OpenAIChatCompletionResponse.Usage.self, forKey: .usage)
        if container.contains(.choices) {
            choices = try container.decode([Choice].self, forKey: .choices)
        } else if usage != nil {
            // Some compatible gateways send the final usage event without choices.
            choices = []
        } else {
            throw OpenAICompatibleProviderError.invalidResponse
        }
    }


    struct Choice: Decodable {
        var delta: Delta
        var finishReason: String?

        enum CodingKeys: String, CodingKey {
            case delta
            case finishReason = "finish_reason"
        }
    }

    struct Delta: Decodable {
        var role: String?
        var content: String?
        var reasoningContent: String?
        var encryptedContent: String?
        var toolCalls: [ToolCallDelta]?

        enum CodingKeys: String, CodingKey {
            case role
            case content
            case reasoningContent = "reasoning_content"
            case encryptedContent = "encrypted_content"
            case toolCalls = "tool_calls"
        }
    }

    struct ToolCallDelta: Decodable {
        var index: Int
        var id: String?
        var type: String?
        var function: FunctionDelta?
    }

    struct FunctionDelta: Decodable {
        var name: String?
        var arguments: String?
    }
}

private struct OpenAIChatCompletionStreamAccumulator {
    private struct ToolCallState {
        var id: String?
        var name: String?
        var arguments = ""
    }

    private var text = ""
    private var reasoningContent = ""
    private var encryptedContent = ""
    private var finishReason: AgentModelFinishReason = .unknown
    private var usage: AgentModelUsage?
    private var rawEvents: [String] = []
    private var toolCalls: [Int: ToolCallState] = [:]
    private var withheldText = ""
    private var isSuppressingTextualToolMarkup = false

    var hasFinishReason: Bool { finishReason != .unknown }

    mutating func append(chunk: OpenAIChatCompletionStreamChunk, rawJSON: String) -> [AgentModelStreamEvent] {
        rawEvents.append(rawJSON)
        if let chunkUsage = chunk.usage {
            usage = chunkUsage.agentModelUsage
        }
        var events: [AgentModelStreamEvent] = []
        for choice in chunk.choices {
            if let reason = choice.finishReason {
                finishReason = AgentModelFinishReason.openAICompatible(finishReason: reason)
            }
            if let content = choice.delta.content, !content.isEmpty {
                text += content
                if let visible = visibleTextDelta(content), !visible.isEmpty {
                    events.append(.textDelta(visible))
                }
            }
            if let reasoning = choice.delta.reasoningContent, !reasoning.isEmpty {
                reasoningContent += reasoning
                events.append(.thinkingDelta(reasoning))
            }
            // 方舟豆包：思考内容加密块由独立 chunk 下发，此时 content 与 reasoning_content
            // 可能均为空。必须捕获 encrypted_content 原文，用于下一轮原样回传。
            if let encrypted = choice.delta.encryptedContent, !encrypted.isEmpty {
                encryptedContent = encrypted
            }
            for toolCall in choice.delta.toolCalls ?? [] {
                var state = toolCalls[toolCall.index] ?? ToolCallState()
                if let id = toolCall.id { state.id = id }
                if let name = toolCall.function?.name, !name.isEmpty { state.name = name }
                let arguments = toolCall.function?.arguments ?? ""
                if !arguments.isEmpty { state.arguments += arguments }
                toolCalls[toolCall.index] = state
                if !arguments.isEmpty {
                    events.append(.toolInputDelta(toolCallID: state.id, name: state.name, partialJSON: arguments))
                }
            }
        }
        return events
    }

    func response() -> AgentModelResponse {
        let structuredCalls = toolCalls.keys.sorted().compactMap { index -> AgentToolCall? in
            guard let state = toolCalls[index], let name = state.name, !name.isEmpty else { return nil }
            return AgentToolCall(id: state.id ?? "call_\(index)", name: name, argumentsJSON: state.arguments)
        }
        let recovered = OpenAITextualToolCallParser.parse(text.isEmpty ? nil : text)
        let calls = structuredCalls.isEmpty ? recovered.toolCalls : structuredCalls
        let hasReasoning = !reasoningContent.isEmpty
        let hasEncrypted = !encryptedContent.isEmpty
        return AgentModelResponse(
            text: recovered.toolCalls.isEmpty ? (text.isEmpty ? nil : text) : recovered.text,
            toolCalls: calls,
            usage: usage,
            finishReason: calls.isEmpty ? finishReason : .toolCalls,
            rawResponseJSON: rawEvents.joined(separator: "\n"),
            providerMetadata: (hasReasoning || hasEncrypted)
                ? AgentModelProviderMetadata(
                    providerID: "openai-compatible",
                    reasoningContent: hasReasoning ? reasoningContent : nil,
                    encryptedContent: hasEncrypted ? encryptedContent : nil
                )
                : nil
        )
    }

    private mutating func visibleTextDelta(_ content: String) -> String? {
        guard !isSuppressingTextualToolMarkup else { return nil }
        let candidate = withheldText + content
        withheldText = ""
        if let range = candidate.range(of: "<tool_call", options: [.caseInsensitive]) {
            isSuppressingTextualToolMarkup = true
            return String(candidate[..<range.lowerBound])
        }
        if let markerStart = candidate.lastIndex(of: "<") {
            let suffix = String(candidate[markerStart...])
            if "<tool_call".hasPrefix(suffix.lowercased()) {
                withheldText = suffix
                return String(candidate[..<markerStart])
            }
        }
        return candidate
    }
}

private enum OpenAITextualToolCallParser {
    struct Parsed {
        var text: String?
        var toolCalls: [AgentToolCall]
    }

    static func parse(_ text: String?) -> Parsed {
        guard let text, text.range(of: "<tool_call", options: [.caseInsensitive]) != nil else {
            return Parsed(text: text, toolCalls: [])
        }
        let blocks = matches(pattern: #"<tool_call\b[^>]*>(.*?)</tool_call\s*>"#, in: text, captureGroup: 1)
        var calls = blocks.enumerated().compactMap { index, block in parseCall(block, index: index) }
        if calls.isEmpty,
           let envelope = matches(pattern: #"<tool_calls\b[^>]*>(.*?)</tool_calls\s*>"#, in: text, captureGroup: 1).first,
           let call = parseCall(envelope, index: 0) {
            calls = [call]
        }
        guard !calls.isEmpty else { return Parsed(text: text, toolCalls: []) }

        var cleaned = replacing(pattern: #"<tool_calls\b[^>]*>.*?</tool_calls\s*>"#, in: text, with: "")
        cleaned = replacing(pattern: #"<tool_call\b[^>]*>.*?</tool_call\s*>"#, in: cleaned, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Parsed(text: cleaned.isEmpty ? nil : cleaned, toolCalls: calls)
    }

    private static func parseCall(_ raw: String, index: Int) -> AgentToolCall? {
        let json = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^```(?:json)?\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*```$"#, with: "", options: .regularExpression)
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let function = object["function"] as? [String: Any]
        guard let name = (object["name"] as? String) ?? (function?["name"] as? String), !name.isEmpty else { return nil }
        let arguments = object["arguments"] ?? function?["arguments"] ?? [String: Any]()
        let argumentsJSON: String
        if let arguments = arguments as? String {
            argumentsJSON = arguments
        } else if JSONSerialization.isValidJSONObject(arguments),
                  let encoded = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]) {
            argumentsJSON = String(decoding: encoded, as: UTF8.self)
        } else {
            argumentsJSON = "{}"
        }
        return AgentToolCall(id: object["id"] as? String ?? "text_call_\(index)", name: name, argumentsJSON: argumentsJSON)
    }

    private static func matches(pattern: String, in text: String, captureGroup: Int) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard captureGroup < match.numberOfRanges,
                  let range = Range(match.range(at: captureGroup), in: text) else { return nil }
            return String(text[range])
        }
    }

    private static func replacing(pattern: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
    }
}

private struct AnyEncodableJSON: Encodable {
    var value: Any

    init(_ value: Any) { self.value = value }

    func encode(to encoder: Encoder) throws {
        switch value {
        case let dictionary as [String: Any]:
            var container = encoder.container(keyedBy: DynamicCodingKey.self)
            for (key, value) in dictionary {
                try container.encode(AnyEncodableJSON(value), forKey: DynamicCodingKey(stringValue: key)!)
            }
        case let array as [Any]:
            var container = encoder.unkeyedContainer()
            for value in array { try container.encode(AnyEncodableJSON(value)) }
        case let string as String:
            var container = encoder.singleValueContainer(); try container.encode(string)
        case let number as NSNumber:
            var container = encoder.singleValueContainer()
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                try container.encode(number.boolValue)
            } else if CFNumberIsFloatType(number) {
                try container.encode(number.doubleValue)
            } else {
                try container.encode(number.int64Value)
            }
        case _ as NSNull:
            var container = encoder.singleValueContainer(); try container.encodeNil()
        default:
            var container = encoder.singleValueContainer(); try container.encode(String(describing: value))
        }
    }
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}
