import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Google Interactions API on the Google AI Ultra plan:
/// `POST <baseURL>/interactions:createPerUserQuota`, with the plan's OAuth
/// access token as a Bearer token.
///
/// Stateless use only: every request sends `store: false` and the whole
/// conversation as typed steps (`user_input`, `thought`, `function_call`,
/// `function_result`, `model_output`). The answer is an SSE stream of step
/// events (`step.start`, `step.delta`, `step.stop`) closed by
/// `interaction.completed`. Ported from pi's `api/google-interactions.ts`.
public final class GoogleInteractionsProvider: APIProvider, @unchecked Sendable {
    public static let apiName = "google-interactions"
    public static let defaultBaseURL = "https://generativelanguage.googleapis.com/v1beta"
    /// Signature value Google documents for replaying function calls the
    /// model did not sign.
    static let skipThoughtSignature = "skip_thought_signature_validator"

    public let api: String
    public let client: HTTPClient

    public init(api: String = GoogleInteractionsProvider.apiName, client: HTTPClient = URLSessionHTTPClient()) {
        self.api = api
        self.client = client
    }

    public func stream(model: Model, context: Context, options: StreamOptions?) -> AssistantMessageStream {
        let out = AssistantMessageStream()
        Task.detached { await self.run(out: out, model: model, context: context, options: options) }
        return out
    }

    static func endpoint(for model: Model, auth: ResolvedProviderAuth?) -> URL? {
        var base = auth?.baseURL ?? (model.baseURL.isEmpty ? defaultBaseURL : model.baseURL)
        while base.hasSuffix("/") { base.removeLast() }
        if !base.hasSuffix("/v1beta") && !base.hasSuffix("/v1") { base += "/v1beta" }
        return URL(string: "\(base)/interactions:createPerUserQuota")
    }

    private func fail(_ out: AssistantMessageStream, model: Model, failure: ProviderFailure) {
        let msg = AssistantMessage.makeError(api: api, model: model, text: failure.message, failure: failure)
        out.push(.error(reason: .error, error: msg))
        out.end(msg)
    }

    private func run(out: AssistantMessageStream, model: Model, context: Context, options: StreamOptions?) async {
        var headers: [String: String] = [
            "content-type": "application/json",
            "accept": "text/event-stream",
        ]
        for (k, v) in model.headers ?? [:] { headers[k] = v }
        if let auth = options?.resolvedAuth {
            applyResolvedAuth(auth, to: &headers)
        } else if let key = options?.apiKey, !key.isEmpty {
            headers["Authorization"] = bearerHeaderValue(key)
        }
        for (k, v) in options?.headers ?? [:] { headers[k] = v }
        guard headers.keys.contains(where: { $0.lowercased() == "authorization" }) else {
            fail(out, model: model, failure: ProviderFailure(
                message: "No credentials for provider: \(model.provider). Run /login to sign in.",
                httpStatus: 401
            ))
            return
        }
        guard let url = Self.endpoint(for: model, auth: options?.resolvedAuth) else {
            fail(out, model: model, failure: ProviderFailure(message: "Invalid base URL: \(model.baseURL)"))
            return
        }
        let body: Data
        do {
            body = try JSONSerialization.data(
                withJSONObject: Self.buildRequest(model: model, context: context, options: options),
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
        } catch {
            fail(out, model: model, failure: ProviderFailure(message: "Failed to encode request: \(error.displayDescription)"))
            return
        }

        do {
            let (response, stream) = try await client.stream(
                url: url,
                method: "POST",
                headers: headers,
                body: body,
                cancellation: options?.cancellation
            )
            if response.statusCode >= 400 {
                let bytes = await ProviderFailure.readBoundedBody(stream)
                let retryAfter = response.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
                var failure = GoogleInteractionsErrors.failure(
                    status: response.statusCode,
                    body: String(decoding: bytes, as: UTF8.self),
                    retryAfterSeconds: retryAfter,
                    modelId: model.id
                )
                failure.requestId = response.value(forHTTPHeaderField: "x-request-id")
                fail(out, model: model, failure: failure)
                return
            }
            let converter = StepConverter(api: api, model: model)
            let driveTask = Task { try await self.drive(events: parseSSE(bytes: stream), out: out, converter: converter, options: options) }
            let cancelReg = options?.cancellation?.onCancel { _ in driveTask.cancel() }
            defer { cancelReg?.cancel() }
            try await driveTask.value
        } catch {
            if options?.cancellation?.isCancelled == true {
                let aborted = AssistantMessage.makeAborted(api: api, model: model)
                out.push(.error(reason: .aborted, error: aborted))
                out.end(aborted)
            } else {
                fail(out, model: model, failure: ProviderFailure.capture(error))
            }
        }
    }

    private func drive(
        events: AsyncThrowingStream<SSEMessage, Error>,
        out: AssistantMessageStream,
        converter: StepConverter,
        options: StreamOptions?
    ) async throws {
        out.push(.start(partial: converter.snapshot()))
        func finish(_ message: AssistantMessage) {
            if message.stopReason == .error || message.stopReason == .aborted {
                out.push(.error(reason: message.stopReason, error: message))
            } else {
                out.push(.done(reason: message.stopReason, message: message))
            }
            out.end(message)
        }
        for try await sse in events {
            if options?.cancellation?.isCancelled == true { break }
            // Google sends `[DONE]` after `interaction.completed`.
            let data = sse.data.trimmingCharacters(in: .whitespaces)
            if data.isEmpty || data == "[DONE]" { continue }
            guard case .object(let event)? = parseJSONObject(data) else { continue }
            if let failure = converter.handle(event, emit: { out.push($0) }) {
                finish(converter.failed(failure))
                return
            }
            if converter.status != nil { break }
        }
        if options?.cancellation?.isCancelled == true {
            finish(converter.aborted())
            return
        }
        guard let status = converter.status else {
            // A stream that closes before `interaction.completed` is an
            // interrupted turn, not a short answer.
            finish(converter.failed(ProviderFailure(message: "Google stream ended before interaction.completed")))
            return
        }
        converter.closeOpenSteps(emit: { out.push($0) })
        switch status {
        case "completed": finish(converter.finished(.stop, raw: status))
        case "requires_action": finish(converter.finished(.toolUse, raw: status))
        case "incomplete": finish(converter.finished(.length, raw: status))
        default:
            finish(converter.failed(ProviderFailure(
                message: "Interaction ended with status \(status)",
                rawStopReason: status
            )))
        }
    }

    // MARK: - Request

    static func buildRequest(model: Model, context: Context, options: StreamOptions?) -> [String: Any] {
        var root: [String: Any] = [
            "model": model.id,
            "store": false,
            "stream": true,
            "input": convertMessages(model: model, messages: TransformMessages.normalize(context.messages, model: model)),
        ]
        if let system = context.systemPrompt, !system.isEmpty {
            root["system_instruction"] = system
        }
        let tools = context.tools ?? []
        if !tools.isEmpty {
            root["tools"] = tools.map { tool -> [String: Any] in
                var entry: [String: Any] = ["type": "function", "name": tool.name, "description": tool.description]
                if let params = anyFromJSONValue(tool.parameters) { entry["parameters"] = params }
                return entry
            }
        }
        var config: [String: Any] = [:]
        // Gemini 4 models cannot turn thinking off; clamping picks the
        // nearest level the model has ("off" goes as the lowest one).
        if model.reasoning, let level = resolveThinkingLevel(model, ModelThinkingLevel(reasoning: options?.reasoning)) {
            config["thinking_level"] = level.lowercased()
            config["thinking_summaries"] = "auto"
        }
        if let maxTokens = OutputTokenPolicy.effectiveLimit(for: model, requested: options?.maxTokens) {
            config["max_output_tokens"] = maxTokens
        }
        if !tools.isEmpty, let choice = options?.toolChoice {
            switch choice {
            case .auto: config["tool_choice"] = "auto"
            case .none: config["tool_choice"] = "none"
            case .required, .tool: config["tool_choice"] = "any"
            }
        }
        if !config.isEmpty { root["generation_config"] = config }
        return root
    }

    /// The transcript as Interactions steps. Signed thought steps are kept
    /// only for the same model; another model's calls get Google's skip
    /// sentinel in front of them.
    static func convertMessages(model: Model, messages: [Message]) -> [[String: Any]] {
        var steps: [[String: Any]] = []
        for message in messages {
            switch message {
            case .system:
                continue
            case .user(let u):
                let content = u.content.map(convertContent)
                if !content.isEmpty { steps.append(["type": "user_input", "content": content]) }
            case .assistant(let a):
                let sameModel = a.provider == model.provider
                    && a.api == model.api
                    && TransformMessages.isSameModelId(a.responseModel ?? a.model, model.id)
                var signed = false
                for block in a.content {
                    switch block {
                    // `TransformMessages.normalize` already made images text.
                    case .fallback, .image:
                        continue
                    case .thinking(let th):
                        let signature = sameModel ? th.thinkingSignature.flatMap { $0.isEmpty ? nil : $0 } : nil
                        let text = th.thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard signature != nil || !text.isEmpty else { continue }
                        if signature == nil && !sameModel {
                            // Another model's reasoning: plain text, never a thought.
                            appendText(th.thinking, to: &steps)
                            continue
                        }
                        var step: [String: Any] = ["type": "thought"]
                        if let signature {
                            step["signature"] = signature
                            signed = true
                        }
                        if !text.isEmpty { step["summary"] = [["type": "text", "text": th.thinking]] }
                        steps.append(step)
                    case .text(let t):
                        appendText(t.text, to: &steps)
                    case .toolCall(let call):
                        // Gemini rejects this turn's function calls without a
                        // signed thought before them (after a model switch
                        // mid tool loop, say); Google's sentinel skips the check.
                        if !signed {
                            steps.append(["type": "thought", "signature": skipThoughtSignature])
                            signed = true
                        }
                        steps.append([
                            "type": "function_call",
                            "id": call.id,
                            "name": call.name,
                            "arguments": anyFromJSONValue(call.arguments) ?? [String: Any](),
                        ])
                    }
                }
            case .toolResult(let tr):
                let text = tr.content.compactMap { block -> String? in
                    if case .text(let t) = block { return t.text } else { return nil }
                }.joined(separator: "\n")
                let media: [[String: Any]] = tr.content.compactMap { block in
                    switch block {
                    case .image(let i): return convertContent(.image(i))
                    case .audio(let a): return convertContent(.audio(a))
                    case .text: return nil
                    }
                }
                var step: [String: Any] = [
                    "type": "function_result",
                    "call_id": tr.toolCallId,
                    "name": tr.toolName,
                ]
                if media.isEmpty {
                    step["result"] = text
                } else {
                    step["result"] = (text.isEmpty ? [] : [["type": "text", "text": text]]) + media
                }
                if tr.isError { step["is_error"] = true }
                steps.append(step)
            }
        }
        return steps
    }

    private static func appendText(_ text: String, to steps: inout [[String: Any]]) {
        guard !text.isEmpty else { return }
        let part: [String: Any] = ["type": "text", "text": text]
        if var last = steps.last, last["type"] as? String == "model_output" {
            last["content"] = (last["content"] as? [[String: Any]] ?? []) + [part]
            steps[steps.count - 1] = last
        } else {
            steps.append(["type": "model_output", "content": [part]])
        }
    }

    private static func convertContent(_ block: UserBlock) -> [String: Any] {
        switch block {
        case .text(let t): return ["type": "text", "text": t.text]
        case .image(let i): return ["type": "image", "mime_type": i.mimeType, "data": i.data]
        case .audio(let a): return ["type": "audio", "mime_type": a.mimeType, "data": a.data]
        }
    }
}

// MARK: - Step events → assistant message

/// Builds the assistant message from step events. Used from one task only.
final class StepConverter: @unchecked Sendable {
    let api: String
    let model: Model
    /// Final interaction status, set by `interaction.completed`.
    private(set) var status: String?
    private var content: [AssistantBlock] = []
    private var responseId: String?
    private var usage = Usage()
    /// Content index of each open step, keyed by the step index on the wire.
    private var blocks: [Int: Int] = [:]
    private var toolArguments: [Int: String] = [:]

    init(api: String, model: Model) {
        self.api = api
        self.model = model
    }

    func snapshot(stopReason: StopReason = .stop) -> AssistantMessage {
        AssistantMessage(
            content: content,
            api: api,
            provider: model.provider,
            model: model.id,
            responseId: responseId,
            usage: usage,
            stopReason: stopReason,
            timestamp: Timestamp.now()
        )
    }

    func finished(_ reason: StopReason, raw: String) -> AssistantMessage {
        snapshot(stopReason: reason)
    }

    func failed(_ failure: ProviderFailure) -> AssistantMessage {
        var message = snapshot(stopReason: .error)
        message.errorMessage = failure.message
        message.failure = failure
        return message
    }

    func aborted() -> AssistantMessage {
        var message = snapshot(stopReason: .aborted)
        message.errorMessage = "Request was aborted"
        return message
    }

    /// Applies one event. Returns a failure when the stream reports one.
    func handle(_ event: [String: JSONValue], emit: (AssistantMessageEvent) -> Void) -> ProviderFailure? {
        guard case .string(let type)? = event["event_type"] else { return nil }
        let index: Int? = {
            if case .int(let i)? = event["index"] { return i }
            if case .double(let d)? = event["index"] { return Int(d) }
            return nil
        }()
        switch type {
        case "step.start":
            if let index, case .object(let step)? = event["step"] { start(index, step, emit: emit) }
        case "step.delta":
            if let index, case .object(let delta)? = event["delta"] { self.delta(index, delta, emit: emit) }
        case "step.stop":
            if let index { stop(index, emit: emit) }
        case "interaction.completed":
            guard case .object(let interaction)? = event["interaction"] else {
                status = "completed"
                return nil
            }
            if responseId == nil, case .string(let id)? = interaction["id"] { responseId = id }
            if case .object(let u)? = interaction["usage"] { setUsage(u) }
            if case .string(let s)? = interaction["status"] { status = s } else { status = "completed" }
        case "error":
            var message = "Google stream error"
            if case .object(let error)? = event["error"], case .string(let text)? = error["message"] { message = text }
            return ProviderFailure(message: message)
        default:
            break
        }
        return nil
    }

    private func start(_ index: Int, _ step: [String: JSONValue], emit: (AssistantMessageEvent) -> Void) {
        guard case .string(let type)? = step["type"] else { return }
        switch type {
        case "thought":
            var signature: String?
            if case .string(let s)? = step["signature"], !s.isEmpty { signature = s }
            content.append(.thinking(ThinkingContent(thinking: "", thinkingSignature: signature)))
            blocks[index] = content.count - 1
            emit(.thinkingStart(contentIndex: content.count - 1, partial: snapshot()))
        case "model_output":
            content.append(.text(TextContent(text: "")))
            blocks[index] = content.count - 1
            emit(.textStart(contentIndex: content.count - 1, partial: snapshot()))
        case "function_call":
            var id = ""
            var name = ""
            if case .string(let s)? = step["id"] { id = s }
            if case .string(let s)? = step["name"] { name = s }
            // Arguments normally stream as `arguments_delta`; a call that
            // arrives whole keeps the ones it came with.
            var arguments: JSONValue = .object([:])
            if case .object(let a)? = step["arguments"], !a.isEmpty { arguments = .object(a) }
            if id.isEmpty { id = "gemini-call-\(index)-\(Timestamp.now())" }
            content.append(.toolCall(ToolCall(id: id, name: name, arguments: arguments)))
            blocks[index] = content.count - 1
            toolArguments[index] = ""
            emit(.toolCallStart(contentIndex: content.count - 1, partial: snapshot()))
        default:
            // Server-side tool steps (code execution, URL context, search)
            // are not requested and not shown.
            break
        }
    }

    private func delta(_ index: Int, _ delta: [String: JSONValue], emit: (AssistantMessageEvent) -> Void) {
        guard let contentIndex = blocks[index], case .string(let type)? = delta["type"] else { return }
        switch (type, content[contentIndex]) {
        case ("text", .text(var t)):
            guard case .string(let text)? = delta["text"], !text.isEmpty else { return }
            t.text += text
            content[contentIndex] = .text(t)
            emit(.textDelta(contentIndex: contentIndex, delta: text, partial: snapshot()))
        case ("thought_summary", .thinking(var th)):
            guard case .object(let c)? = delta["content"], case .string("text")? = c["type"],
                  case .string(let text)? = c["text"], !text.isEmpty else { return }
            th.thinking += text
            content[contentIndex] = .thinking(th)
            emit(.thinkingDelta(contentIndex: contentIndex, delta: text, partial: snapshot()))
        case ("thought_signature", .thinking(var th)):
            guard case .string(let signature)? = delta["signature"] else { return }
            th.thinkingSignature = (th.thinkingSignature ?? "") + signature
            content[contentIndex] = .thinking(th)
        case ("arguments_delta", .toolCall(var call)):
            guard case .string(let piece)? = delta["arguments"], !piece.isEmpty else { return }
            let text = (toolArguments[index] ?? "") + piece
            toolArguments[index] = text
            if let parsed = StreamedToolArguments.object(text) { call.arguments = .object(parsed) }
            content[contentIndex] = .toolCall(call)
            emit(.toolCallDelta(contentIndex: contentIndex, delta: piece, partial: snapshot()))
        default:
            break
        }
    }

    private func stop(_ index: Int, emit: (AssistantMessageEvent) -> Void) {
        guard let contentIndex = blocks.removeValue(forKey: index) else { return }
        switch content[contentIndex] {
        case .text(let t):
            emit(.textEnd(contentIndex: contentIndex, content: t.text, partial: snapshot()))
        case .thinking(let th):
            emit(.thinkingEnd(contentIndex: contentIndex, content: th.thinking, partial: snapshot()))
        case .toolCall(var call):
            let text = toolArguments.removeValue(forKey: index) ?? ""
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let decoded = StreamedToolArguments.decode(text)
                call.arguments = decoded.arguments
                call.unparsedArguments = decoded.unparsed
            }
            content[contentIndex] = .toolCall(call)
            emit(.toolCallEnd(contentIndex: contentIndex, toolCall: call, partial: snapshot()))
        case .fallback, .image:
            break
        }
    }

    /// Ends steps Google left open when the interaction completed.
    func closeOpenSteps(emit: (AssistantMessageEvent) -> Void) {
        for index in blocks.keys.sorted() { stop(index, emit: emit) }
    }

    private func setUsage(_ u: [String: JSONValue]) {
        func int(_ key: String) -> Int {
            switch u[key] {
            case .int(let v)?: return v
            case .double(let v)?: return Int(v)
            default: return 0
            }
        }
        let cached = int("total_cached_tokens")
        let thought = int("total_thought_tokens")
        usage.input = int("total_input_tokens") - cached
        usage.output = int("total_output_tokens") + thought
        usage.cacheRead = cached
        usage.cacheWrite = 0
        usage.reasoning = thought
        usage.totalTokens = int("total_tokens")
    }
}
