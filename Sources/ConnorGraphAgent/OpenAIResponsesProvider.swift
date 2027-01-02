import CryptoKit
import Foundation
import ConnorGraphSearch

public struct OpenAIResponsesConfig: Sendable, Equatable {
    public var baseURL: URL
    public var apiKey: String
    public var model: String
    public var extraHeaders: [String: String]
    public var apiKeyHeaderKind: OpenAICompatibleAPIKeyHeaderKind
    public var reasoningEffort: String?
    public var includeEncryptedReasoning: Bool
    public var requestTimeout: TimeInterval
    public var explicitVisionSupport: Bool?

    public init(
        baseURL: URL,
        apiKey: String,
        model: String,
        extraHeaders: [String: String] = [:],
        apiKeyHeaderKind: OpenAICompatibleAPIKeyHeaderKind = .bearer,
        reasoningEffort: String? = nil,
        includeEncryptedReasoning: Bool = false,
        requestTimeout: TimeInterval = 300,
        explicitVisionSupport: Bool? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.extraHeaders = extraHeaders
        self.apiKeyHeaderKind = apiKeyHeaderKind
        self.reasoningEffort = reasoningEffort
        self.includeEncryptedReasoning = includeEncryptedReasoning
        self.requestTimeout = requestTimeout
        self.explicitVisionSupport = explicitVisionSupport
    }

    public var requestModel: String {
        model
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? model.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct OpenAIResponsesProvider<Client: AgentHTTPClient>: AgentModelProvider, StreamingAgentModelProvider, AgentGeneratedMediaProvider, LLMProvider, Sendable {
    public var config: OpenAIResponsesConfig
    public var httpClient: Client
    public var sseClient: (any AgentSSEHTTPClient)?

    public var modelID: String { config.requestModel }
    public var capabilityProfile: AgentModelCapabilityProfile {
        AgentModelCapabilityKernel.profile(providerKind: .openAIResponses, modelID: config.requestModel, explicitVisionSupport: config.explicitVisionSupport)
    }
    public var capabilities: AgentModelCapabilities { capabilityProfile.agentCapabilities }

    public init(config: OpenAIResponsesConfig, httpClient: Client, sseClient: (any AgentSSEHTTPClient)? = nil) {
        self.config = config
        self.httpClient = httpClient
        self.sseClient = sseClient
    }

    public func complete(prompt: String, context: AgentContext) async throws -> LLMResponse {
        let response = try await complete(AgentModelRequest(messages: [
            AgentModelMessage(role: .system, content: "You are Connor, a concise and helpful graph-memory-native assistant."),
            AgentModelMessage(role: .user, content: "Question:\n\(prompt)")
        ]))
        guard let text = response.text, !text.isEmpty else { throw OpenAICompatibleProviderError.missingAssistantMessage }
        return LLMResponse(text: text, citations: [])
    }

    public func healthCheck() async throws -> LLMProviderHealthCheckResult {
        let context = AgentContext(query: "provider-health-check", items: [])
        let response = try await complete(prompt: "Reply with exactly: OK", context: context)
        return LLMProviderHealthCheckResult(
            ok: !response.text.isEmpty,
            model: config.requestModel,
            message: response.text
        )
    }

    private static var visionDegradationWarning: String { "⚠️ 当前模型不支持图片输入，已自动发送文字内容。图片内容已忽略。" }

    public func complete(_ request: AgentModelRequest) async throws -> AgentModelResponse {
        var client = httpClient
        do {
            let httpRequest = try makeRequest(request, stream: false)
            let response = try await client.send(httpRequest)
            if response.statusCode < 200 || response.statusCode >= 300 {
                throw OpenAICompatibleProviderError.httpStatus(
                    response.statusCode,
                    message: OpenAICompatibleProvider<Client>.errorMessage(from: response.body)
                )
            }
            return try OpenAIResponsesParser.parseResponse(response.body, model:modelID)
        } catch OpenAICompatibleProviderError.unsupportedVisionInput {
            guard request.containsImageInput else { throw OpenAICompatibleProviderError.unsupportedVisionInput(model: capabilityProfile.modelID, reason: "vision not supported") }
            let stripped = request.stripImageContent()
            let httpRequest = try makeRequest(stripped, stream: false)
            let response = try await client.send(httpRequest)
            if response.statusCode < 200 || response.statusCode >= 300 {
                throw OpenAICompatibleProviderError.httpStatus(
                    response.statusCode,
                    message: OpenAICompatibleProvider<Client>.errorMessage(from: response.body)
                )
            }
            var result = try OpenAIResponsesParser.parseResponse(response.body, model:modelID)
            result.warnings.append(Self.visionDegradationWarning)
            return result
        }
    }

    public func generateMedia(_ request: AgentGeneratedMediaRequest) -> AsyncThrowingStream<AgentGeneratedMediaEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    guard request.kind == .image else {
                        throw OpenAIGeneratedMediaError.unsupportedRequestKind
                    }
                    switch CurrentModelMediaCapabilityGate.decision(modelID: modelID, capabilities: capabilities, requestKind: .image) {
                    case .supported: break
                    case .unsupportedByCurrentModel(let reason): throw OpenAIGeneratedMediaError.unsupportedByCurrentModel(reason)
                    }
                    continuation.yield(.started)
                    var client = httpClient
                    let httpRequest = try makeImageGenerationRequest(request)
                    let response = try await sendImageGenerationRequestWithRetry(httpRequest, using: &client)
                    let result = try OpenAIImageGenerationParser.parse(response.body)
                    guard let data = Data(base64Encoded: result.base64, options: [.ignoreUnknownCharacters]), !data.isEmpty else {
                        throw OpenAIGeneratedMediaError.invalidBase64
                    }
                    let temporaryURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("connor-generated-\(UUID().uuidString).\(result.fileExtension)")
                    try data.write(to: temporaryURL, options: [.atomic])
                    continuation.yield(.completed(AgentGeneratedMediaArtifact(
                        temporaryFileURL: temporaryURL,
                        mimeType: result.mimeType,
                        byteCount: Int64(data.count),
                        generationMetadata: AgentAttachmentGenerationMetadata(
                            providerID: "openai-responses",
                            modelID: modelID,
                            responseID: result.responseID,
                            toolCallID: result.toolCallID,
                            revisedPrompt: result.revisedPrompt,
                            parameters: request.options
                        )
                    )))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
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
                        let httpRequest = try makeRequest(request, stream: true)
                        let frames = try await sseClient.stream(httpRequest)
                        var accumulator = OpenAIResponsesStreamAccumulator(model:modelID)
                        for try await frame in frames {
                            for payload in OpenAIResponsesSSEParser.payloads(from: frame) {
                                guard payload != "[DONE]" else { continue }
                                for event in try accumulator.append(payload: payload) {
                                    continuation.yield(event)
                                }
                            }
                        }
                        if let response = accumulator.completedResponse {
                            continuation.yield(.completed(response))
                        }
                        continuation.finish()
                    } catch OpenAICompatibleProviderError.unsupportedVisionInput {
                        guard request.containsImageInput else { throw OpenAICompatibleProviderError.unsupportedVisionInput(model: capabilityProfile.modelID, reason: "vision not supported") }
                        let stripped = request.stripImageContent()
                        let httpRequest = try makeRequest(stripped, stream: true)
                        let frames = try await sseClient.stream(httpRequest)
                        var accumulator = OpenAIResponsesStreamAccumulator(model:modelID)
                        for try await frame in frames {
                            for payload in OpenAIResponsesSSEParser.payloads(from: frame) {
                                guard payload != "[DONE]" else { continue }
                                for event in try accumulator.append(payload: payload) {
                                    continuation.yield(event)
                                }
                            }
                        }
                        if var response = accumulator.completedResponse {
                            response.warnings.append(Self.visionDegradationWarning)
                            continuation.yield(.completed(response))
                        }
                        continuation.finish()
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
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

    /// 图片生成请求的有限退避重试：502/503/504 等上游临时错误重试最多 3 次
    /// （含首次请求），指数退避 0.5s → 1s → 2s；最终失败时把状态码与上游错误体一起透出。
    private func sendImageGenerationRequestWithRetry(
        _ request: AgentHTTPRequest,
        using client: inout Client
    ) async throws -> AgentHTTPResponse {
        var attempt = 0
        while true {
            attempt += 1
            let response = try await client.send(request)
            if (200..<300).contains(response.statusCode) {
                return response
            }
            let retriable = OpenAIImageGenerationRetry.retriableStatusCodes.contains(response.statusCode)
            if retriable && attempt < OpenAIImageGenerationRetry.maxAttempts {
                let delay = OpenAIImageGenerationRetry.baseDelay * pow(2.0, Double(attempt - 1))
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                continue
            }
            let upstreamMessage = OpenAICompatibleProvider<Client>.errorMessage(from: response.body)
            throw OpenAIGeneratedMediaError.providerRejected(statusCode: response.statusCode, upstreamMessage: upstreamMessage)
        }
    }

    private func makeImageGenerationRequest(_ request: AgentGeneratedMediaRequest) throws -> AgentHTTPRequest {
        let endpoint = config.baseURL.appendingPathComponent("responses")
        var tool: [String: Any] = ["type": "image_generation"]
        if request.imageAction == .edit {
            tool["action"] = "edit"
        }
        for key in ["size", "quality", "format", "background"] {
            if let value = request.options[key], !value.isEmpty { tool[key] = value }
        }
        let input: Any
        if request.imageAction == .edit, !request.inputImages.isEmpty {
            var content: [[String: Any]] = [["type": "input_text", "text": request.prompt]]
            content.append(contentsOf: request.inputImages.map {
                ["type": "input_image", "image_url": $0.dataURL]
            })
            input = [["role": "user", "content": content]]
        } else {
            input = request.prompt
        }
        let body: [String: Any] = [
            "model": config.requestModel,
            "input": input,
            "tools": [tool],
            "tool_choice": ["type": "image_generation"],
            "store": false
        ]
        return AgentHTTPRequest(
            url: endpoint,
            method: "POST",
            headers: requestHeaders(),
            body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
            timeoutInterval: config.requestTimeout
        )
    }

    private func makeRequest(_ request: AgentModelRequest, stream: Bool) throws -> AgentHTTPRequest {
        try validateVisionSendAllowed(request)
        let endpoint = config.baseURL.appendingPathComponent("responses")
        var body: [String: Any] = [
            "model": config.requestModel,
            "input": inputItems(for: request),
            "store": false
        ]
        // 默认不发送 max_output_tokens（由服务端默认决定）；互动网页等长任务显式放大。
        if let maxTokens = request.maxTokens { body["max_output_tokens"] = maxTokens }
        // GPT-5.6 and GPT-6 reject sampling parameters.
        if request.temperature > 0 && !config.requestModel.hasPrefix("gpt-5.6") && !config.requestModel.hasPrefix("gpt-6") { body["temperature"] = request.temperature }
        if stream { body["stream"] = true }
        if let reasoningEffort = config.reasoningEffort, !reasoningEffort.isEmpty {
            body["reasoning"] = ["effort": reasoningEffort]
        }
        if config.baseURL.host?.lowercased().hasSuffix("openai.com") == true,
           let cache = request.promptCacheContext {
            let identity = [
                config.requestModel,
                cache.promptVersion,
                cache.stableToolBundleVersion
            ].joined(separator: "\u{1F}")
            let digest = SHA256.hash(data: Data(identity.utf8))
                .prefix(12)
                .map { String(format: "%02x", $0) }
                .joined()
            body["prompt_cache_key"] = "connor:\(digest)"
        }
        if config.includeEncryptedReasoning {
            body["include"] = ["reasoning.encrypted_content"]
        }
        let tools = request.tools.map { tool in
            [
                "type": "function",
                "name": tool.name,
                "description": tool.description,
                "parameters": tool.inputSchema.jsonObject,
                "strict": tool.inputSchema.isOpenAIStrictCompatible
            ] as [String: Any]
        }
        if !tools.isEmpty {
            body["tools"] = tools
            body["tool_choice"] = request.toolChoice.rawValue
        }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return AgentHTTPRequest(url: endpoint, method: "POST", headers: requestHeaders(), body: data, timeoutInterval: config.requestTimeout)
    }

    private func inputItems(for request: AgentModelRequest) -> [[String: Any]] {
        AgentModelMessageProtocolRepair.repairing(request.messages).enumerated().flatMap { index, message -> [[String: Any]] in
            let role = projectedRole(for: message, index: index, instructionPlacement: request.instructionPlacement)
            switch message.role {
            case .tool:
                return [[
                    "type": "function_call_output",
                    "call_id": message.toolCallID ?? message.id,
                    "output": message.content
                ]]
            case .assistant:
                if let preservedItems = preservedOutputItems(for: message) {
                    return preservedItems
                }
                guard message.toolCalls?.isEmpty == false else {
                    return [inputMessageItem(for: message, role: role)]
                }
                return message.toolCalls?.map { call in
                    [
                        "type": "function_call",
                        "call_id": call.id,
                        "name": call.name,
                        "arguments": call.argumentsJSON
                    ]
                } ?? []
            default:
                return [inputMessageItem(for: message, role: role)]
            }
        }
    }

    private func inputMessageItem(for message: AgentModelMessage, role: String) -> [String: Any] {
        var item: [String: Any] = ["role": role]
        if let contentParts = responsesContentParts(for: message), !contentParts.isEmpty {
            item["content"] = contentParts
        } else {
            item["content"] = message.content
        }
        return item
    }

    private func preservedOutputItems(for message: AgentModelMessage) -> [[String: Any]]? {
        guard message.providerMetadata?.providerID == "openai-responses",
              let rawItems = message.providerMetadata?.rawOutputItemsJSON,
              let data = rawItems.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !items.isEmpty
        else { return nil }
        // When there is no executed call list, the raw output items are already the
        // authoritative content (for example a text-only final turn).
        guard let selectedCalls = message.toolCalls, !selectedCalls.isEmpty else { return items }
        let selectedByID = Dictionary(selectedCalls.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reconciled: [[String: Any]] = []
        var appendedCallIDs = Set<String>()
        for item in items {
            guard item["type"] as? String == "function_call",
                  let callID = (item["call_id"] as? String) ?? (item["id"] as? String) else {
                // Keep reasoning, message, and other items so the encrypted reasoning
                // content required for continuation is passed back unchanged.
                reconciled.append(item)
                continue
            }
            guard let call = selectedByID[callID] else { continue } // deferred/unexecuted call
            reconciled.append([
                "type": "function_call",
                "call_id": call.id,
                "name": call.name,
                "arguments": call.argumentsJSON
            ])
            appendedCallIDs.insert(callID)
        }
        for call in selectedCalls where !appendedCallIDs.contains(call.id) {
            reconciled.append([
                "type": "function_call",
                "call_id": call.id,
                "name": call.name,
                "arguments": call.argumentsJSON
            ])
        }
        return reconciled.isEmpty ? nil : reconciled
    }

    private func responsesContentParts(for message: AgentModelMessage) -> [[String: Any]]? {
        guard let parts = message.contentParts, !parts.isEmpty else { return nil }
        let mapped = parts.compactMap { part -> [String: Any]? in
            switch part.kind {
            case .text:
                guard let text = part.text, !text.isEmpty else { return nil }
                return ["type": "input_text", "text": text]
            case .imageDataURL:
                guard let dataURL = part.dataURL, !dataURL.isEmpty else { return nil }
                var object: [String: Any] = ["type": "input_image", "image_url": dataURL]
                if let detail = part.detail, !detail.isEmpty { object["detail"] = detail }
                return object
            }
        }
        return mapped.isEmpty ? nil : mapped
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

    private func projectedRole(for message: AgentModelMessage, index: Int, instructionPlacement: AgentInstructionPlacement) -> String {
        guard index == 0, message.role == .system else { return message.role.rawValue }
        switch instructionPlacement {
        case .developerMessage:
            return "developer"
        case .systemMessage, .providerNativeSystem:
            return "system"
        }
    }
}

public extension OpenAIResponsesProvider where Client == URLSessionAgentHTTPClient {
    init(config: OpenAIResponsesConfig) {
        self.init(config: config, httpClient: URLSessionAgentHTTPClient(), sseClient: URLSessionAgentSSEHTTPClient())
    }
}

public enum OpenAIGeneratedMediaError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedRequestKind
    case unsupportedByCurrentModel(String)
    case providerRejected(statusCode: Int, upstreamMessage: String?)
    case missingImageResult
    case invalidBase64

    public var errorDescription: String? {
        switch self {
        case .unsupportedRequestKind:
            return "OpenAI Responses 图片生成仅支持图片 (image) 请求。"
        case .unsupportedByCurrentModel(let reason):
            return reason
        case .providerRejected(let statusCode, let upstreamMessage):
            if let upstreamMessage, !upstreamMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "图片生成服务返回 HTTP \(statusCode)：\(upstreamMessage)"
            }
            return "图片生成服务返回 HTTP \(statusCode)。"
        case .missingImageResult:
            return "图片生成响应中缺少图片结果。"
        case .invalidBase64:
            return "图片生成响应中的 base64 数据无法解码。"
        }
    }
}

/// 图片生成上游请求的有限退避重试策略：502/503/504 等临时故障重试。
enum OpenAIImageGenerationRetry {
    static let retriableStatusCodes: Set<Int> = [408, 425, 429, 500, 502, 503, 504]
    static let maxAttempts = 3
    static let baseDelay: TimeInterval = 0.5
}

private enum OpenAIImageGenerationParser {
    struct Result {
        var base64: String
        var mimeType: String
        var fileExtension: String
        var responseID: String?
        var toolCallID: String?
        var revisedPrompt: String?
    }

    static func parse(_ data: Data) throws -> Result {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAIGeneratedMediaError.missingImageResult
        }
        let output = object["output"] as? [[String: Any]] ?? []
        guard let call = output.first(where: { $0["type"] as? String == "image_generation_call" }),
              let base64 = call["result"] as? String, !base64.isEmpty else {
            throw OpenAIGeneratedMediaError.missingImageResult
        }
        let format = (call["output_format"] as? String ?? "png").lowercased()
        let mime = format == "jpeg" || format == "jpg" ? "image/jpeg" : format == "webp" ? "image/webp" : "image/png"
        return Result(
            base64: base64,
            mimeType: mime,
            fileExtension: format == "jpeg" ? "jpg" : format,
            responseID: object["id"] as? String,
            toolCallID: call["id"] as? String,
            revisedPrompt: call["revised_prompt"] as? String
        )
    }
}

private enum OpenAIResponsesParser {
    static func parseResponse(_ data: Data, model: String) throws -> AgentModelResponse {
        let object = try jsonObject(from: data)
        return try parseResponseObject(object, model:model, rawJSON: String(data: data, encoding: .utf8))
    }

    static func parseResponseObject(_ object: [String: Any], model: String, rawJSON: String?) throws -> AgentModelResponse {
        let output = object["output"] as? [[String: Any]] ?? []
        let outputText = text(from: output)
        let toolCalls = functionCalls(from: output)
        let usage = usage(from: object["usage"] as? [String: Any])
        let rawOutputItemsJSON = try? jsonString(output)
        let responseID = object["id"] as? String
        let status = object["status"] as? String
        let failure = object["error"] as? [String:Any]
        let reason = (object["incomplete_details"] as? [String:Any])?["reason"] as? String
        if status == "failed" || status == "cancelled" || failure != nil {
            throw ModelServiceFailure(model:model, reason:failure?["code"] as? String ?? reason)
        }
        if status == "incomplete", let reason, !["max_output_tokens","max_tokens","length"].contains(reason) {
            throw ModelServiceFailure(model:model, reason:reason)
        }
        let finishReason: AgentModelFinishReason
        if status == "incomplete" {
            // status == "incomplete" 表示响应被 max_output_tokens 等输出上限截断，
            // 必须保留为 .length，避免运行时把半截文本当成完整最终答复。
            finishReason = .length
        } else if !toolCalls.isEmpty {
            finishReason = .toolCalls
        } else {
            finishReason = .stop
        }
        let metadata = AgentModelProviderMetadata(
            providerID: "openai-responses",
            rawOutputItemsJSON: rawOutputItemsJSON,
            stopReason: status,
            responseID: responseID,
            reasoningEncryptedContentPresent: rawOutputItemsJSON?.contains("encrypted_content") == true
        )
        return AgentModelResponse(
            text: outputText,
            toolCalls: toolCalls,
            usage: usage,
            finishReason: finishReason,
            rawResponseJSON: rawJSON,
            providerMetadata: metadata
        )
    }

    private static func text(from output: [[String: Any]]) -> String? {
        let parts = output.flatMap { item -> [String] in
            if item["type"] as? String == "message", let content = item["content"] as? [[String: Any]] {
                return content.compactMap { part in
                    guard ["output_text", "text"].contains(part["type"] as? String ?? "") else { return nil }
                    return part["text"] as? String
                }
            }
            if item["type"] as? String == "output_text" { return [item["text"] as? String].compactMap { $0 } }
            return []
        }
        let text = parts.joined()
        return text.isEmpty ? nil : text
    }

    private static func functionCalls(from output: [[String: Any]]) -> [AgentToolCall] {
        output.compactMap { item in
            guard item["type"] as? String == "function_call" else { return nil }
            let id = (item["call_id"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString
            guard let name = item["name"] as? String else { return nil }
            let arguments = item["arguments"] as? String ?? "{}"
            return AgentToolCall(id: id, name: name, argumentsJSON: arguments)
        }
    }

    private static func usage(from object: [String: Any]?) -> AgentModelUsage? {
        guard let object else { return nil }
        let prompt = object["input_tokens"] as? Int ?? object["prompt_tokens"] as? Int ?? 0
        let completion = object["output_tokens"] as? Int ?? object["completion_tokens"] as? Int ?? 0
        let total = object["total_tokens"] as? Int
        let details = object["input_tokens_details"] as? [String: Any]
            ?? object["prompt_tokens_details"] as? [String: Any]
        return AgentModelUsage(
            promptTokens: prompt,
            completionTokens: completion,
            totalTokens: total,
            cacheCreationInputTokens: details?["cache_write_tokens"] as? Int,
            cacheReadInputTokens: details?["cached_tokens"] as? Int
        )
    }

    static func jsonObject(from data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAICompatibleProviderError.invalidResponse
        }
        return object
    }

    static func jsonString(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? ""
    }
}

private enum OpenAIResponsesSSEParser {
    static func payloads(from frame: String) -> [String] {
        frame
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("data:") else { return nil }
                return String(trimmed.dropFirst("data:".count)).trimmingCharacters(in: .whitespaces)
            }
    }
}

private struct OpenAIResponsesStreamAccumulator {
    let model: String
    var completedResponse: AgentModelResponse?
    private var functionCallsByOutputIndex: [Int: (callID: String?, name: String?, arguments: String)] = [:]

    mutating func append(payload: String) throws -> [AgentModelStreamEvent] {
        let object = try OpenAIResponsesParser.jsonObject(from: Data(payload.utf8))
        guard let type = object["type"] as? String else { return [.rawProviderEvent(payload)] }
        switch type {
        case "response.output_text.delta":
            return [object["delta"] as? String].compactMap { $0 }.map(AgentModelStreamEvent.textDelta)
        case "response.output_item.added":
            if let outputIndex = object["output_index"] as? Int,
               let item = object["item"] as? [String: Any],
               item["type"] as? String == "function_call" {
                functionCallsByOutputIndex[outputIndex] = (
                    callID: item["call_id"] as? String ?? item["id"] as? String,
                    name: item["name"] as? String,
                    arguments: item["arguments"] as? String ?? ""
                )
            }
            return [.rawProviderEvent(payload)]
        case "response.function_call_arguments.delta":
            let outputIndex = object["output_index"] as? Int ?? 0
            let delta = object["delta"] as? String ?? ""
            var existing = functionCallsByOutputIndex[outputIndex] ?? (callID: nil, name: nil, arguments: "")
            existing.arguments += delta
            functionCallsByOutputIndex[outputIndex] = existing
            return [.toolInputDelta(toolCallID: existing.callID, name: existing.name, partialJSON: delta)]
        case "response.function_call_arguments.done":
            if let outputIndex = object["output_index"] as? Int,
               let item = object["item"] as? [String: Any] {
                functionCallsByOutputIndex[outputIndex] = (
                    callID: item["call_id"] as? String ?? item["id"] as? String,
                    name: item["name"] as? String,
                    arguments: item["arguments"] as? String ?? ""
                )
            }
            return [.rawProviderEvent(payload)]
        case "response.completed", "response.incomplete":
            guard var response = object["response"] as? [String:Any] else {
                throw ModelServiceFailure(model:model, reason:nil)
            }
            if type == "response.incomplete" { response["status"] = "incomplete" }
            completedResponse = try OpenAIResponsesParser.parseResponseObject(response, model:model,
                rawJSON:try? OpenAIResponsesParser.jsonString(response))
            return [.rawProviderEvent(payload)]
        case "error", "response.failed", "response.cancelled":
            let response = object["response"] as? [String:Any] ?? object
            let failure = response["error"] as? [String:Any] ?? response
            throw ModelServiceFailure(model:model, reason:failure["code"] as? String)
        default:
            return [.rawProviderEvent(payload)]
        }
    }
}
